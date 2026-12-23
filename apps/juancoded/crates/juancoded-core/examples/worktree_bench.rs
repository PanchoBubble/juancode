//! What an isolated session's checkout costs, by stage, without starting an agent.
//!
//! Point it at a throwaway clone: it cuts slots in `<repo>-worktrees`, and removes
//! only the ones it made.
//!
//! Run: cargo run --release -p juancoded-core --example worktree_bench -- <repo> [runs]

use juancoded_core::worktree::{self, pool};

fn main() {
    let mut args = std::env::args().skip(1);
    let repo = args
        .next()
        .expect("usage: worktree_bench <repo clone> [runs]");
    let runs: usize = args.next().and_then(|n| n.parse().ok()).unwrap_or(5);
    let vacant = |_: &str| true;
    let settings = pool::Pool {
        max_idle: pool::DEFAULT_MAX_IDLE_PER_REPO,
        vacate: &vacant,
        reclaim: None,
    };
    let mut made = Vec::new();
    for release in [false, true] {
        for run in 0..runs {
            let name = format!("bench-{}-{release}-{run}", std::process::id());
            let (tree, s) = pool::create_timed(&repo, &name, &settings).expect("a worktree");
            println!(
                "reused {:5}  root {:6.1}  base {:6.1}  checkout {:7.1}  modules {:6.1}  total {:7.1} ms",
                s.reused_slot,
                s.repo_root_ms,
                s.base_ref_ms,
                s.worktree_add_ms,
                s.link_modules_ms,
                s.repo_root_ms + s.base_ref_ms + s.worktree_add_ms + s.link_modules_ms
            );
            if release {
                pool::release(&tree.path, settings.max_idle).expect("released");
            }
            made.push(tree.path);
        }
    }
    for path in made {
        let _ = worktree::remove(&path);
    }
}
