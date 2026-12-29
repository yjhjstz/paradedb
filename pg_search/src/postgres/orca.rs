// Copyright (c) 2023-2025 ParadeDB, Inc.
//
// This file is part of ParadeDB - Postgres for Search and Analytics
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
// GNU Affero General Public License for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with this program. If not, see <http://www.gnu.org/licenses/>.

//! Keeps ORCA away from queries that use pg_search.
//!
//! ORCA has no support for our custom scans.  Worse, it folds constants in the whole query tree
//! with the [`pg_sys::PlannerInfo`] of the outermost query, so our support functions resolve the
//! columns of a subquery against the wrong range table.  That either fails or, when it happens to
//! find something, silently searches the wrong column or the wrong table's index.
//!
//! So whatever `optimizer` is set to, plan these queries with the Postgres planner.  All other
//! queries are still ORCA's.

use crate::gucs;
use pgrx::{is_a, pg_guard, pg_sys};
use std::ffi::c_void;
use std::sync::atomic::{AtomicU64, Ordering};

static mut PREV_PLANNER_HOOK: pg_sys::planner_hook_type = None;

/// How many search conditions ORCA has asked our support functions to rewrite in this backend.
static SEARCHES_SEEN_BY_ORCA: AtomicU64 = AtomicU64::new(0);

pub unsafe fn register() {
    PREV_PLANNER_HOOK = pg_sys::planner_hook;
    pg_sys::planner_hook = Some(pg_search_planner);
}

/// Is `root` the one ORCA folds constants with?  If so it can't be used to resolve a Var, and the
/// caller must leave its expression alone: the plan is going to be thrown away.
///
/// We only get here for conditions that [`uses_pg_search`] can't see, i.e. those that appear when
/// a SQL function is inlined.
pub unsafe fn is_orca_root(root: *mut pg_sys::PlannerInfo) -> bool {
    // the Postgres planner always sets a config, ORCA never does
    let is_orca = (*root).config.is_null();
    if is_orca {
        SEARCHES_SEEN_BY_ORCA.fetch_add(1, Ordering::Relaxed);
    }
    is_orca
}

#[pg_guard]
unsafe extern "C-unwind" fn pg_search_planner(
    parse: *mut pg_sys::Query,
    query_string: *const std::ffi::c_char,
    cursor_options: i32,
    bound_params: pg_sys::ParamListInfo,
    optimizer_options: *mut pg_sys::OptimizerOptions,
) -> *mut pg_sys::PlannedStmt {
    let plan = || {
        #[allow(static_mut_refs)]
        match PREV_PLANNER_HOOK {
            // Calling a bare function pointer isn't guarded by pgrx.  Without this, an ERROR would
            // jump over our stack frames and `DisableOrca` would never be dropped.
            Some(prev_hook) => pg_sys::ffi::pg_guard_ffi_boundary(|| {
                prev_hook(
                    parse,
                    query_string,
                    cursor_options,
                    bound_params,
                    optimizer_options,
                )
            }),
            None => pg_sys::standard_planner(
                parse,
                query_string,
                cursor_options,
                bound_params,
                optimizer_options,
            ),
        }
    };

    // segments never use ORCA
    if !pg_sys::optimizer || !gucs::is_gp_coordinator() {
        return plan();
    }

    if uses_pg_search(parse) {
        pgrx::debug1!("query uses pg_search, falling back to the Postgres planner");
        let _guard = DisableOrca::new();
        return plan();
    }

    let seen_before = SEARCHES_SEEN_BY_ORCA.load(Ordering::Relaxed);
    let stmt = plan();
    if (*stmt).planGen == pg_sys::PlanGenerator::PLANGEN_OPTIMIZER
        && SEARCHES_SEEN_BY_ORCA.load(Ordering::Relaxed) != seen_before
    {
        // ORCA works on a copy of the Query, so the original is still good for planning again
        pgrx::debug1!("inlined function uses pg_search, planning again with the Postgres planner");
        let _guard = DisableOrca::new();
        return plan();
    }
    stmt
}

/// Turns `optimizer` off until dropped, including when planning fails.
///
/// This goes around the GUC machinery on purpose: the user's setting doesn't change, and it works
/// even if `optimizer_control` forbids changing it.
struct DisableOrca {
    saved: bool,
}

impl DisableOrca {
    unsafe fn new() -> Self {
        let saved = pg_sys::optimizer;
        pg_sys::optimizer = false;
        Self { saved }
    }
}

impl Drop for DisableOrca {
    fn drop(&mut self) {
        unsafe { pg_sys::optimizer = self.saved }
    }
}

/// Does `query` call any of our functions, at any level?
///
/// Our operators live in `pg_catalog`, but the functions behind them are all in `paradedb`.
unsafe fn uses_pg_search(query: *mut pg_sys::Query) -> bool {
    #[pg_guard]
    unsafe extern "C-unwind" fn is_our_function(funcid: pg_sys::Oid, context: *mut c_void) -> bool {
        funcid.to_u32() >= pg_sys::FirstNormalObjectId
            && pg_sys::get_func_namespace(funcid) == *context.cast::<pg_sys::Oid>()
    }

    #[pg_guard]
    unsafe extern "C-unwind" fn walker(node: *mut pg_sys::Node, context: *mut c_void) -> bool {
        if node.is_null() {
            return false;
        }
        if is_a(node, pg_sys::NodeTag::T_Query) {
            return pg_sys::query_tree_walker(node.cast(), Some(walker), context, 0);
        }
        pg_sys::check_functions_in_node(node, Some(is_our_function), context)
            || pg_sys::expression_tree_walker(node, Some(walker), context)
    }

    // pg_search can be preloaded without being installed in this database
    let mut schema = pg_sys::get_namespace_oid(c"paradedb".as_ptr(), true);
    schema != pg_sys::Oid::INVALID && walker(query.cast(), (&mut schema as *mut pg_sys::Oid).cast())
}
