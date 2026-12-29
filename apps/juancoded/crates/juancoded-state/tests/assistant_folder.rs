//! A CLI with no send check must not start in the Assistant folder (juancode-y7is).

mod harness;

use harness::Harness;
use juancoded_core::model::ProviderId;
use juancoded_state::registry::CreateRequest;

fn request(provider: ProviderId, cwd: &str) -> CreateRequest {
    CreateRequest {
        provider,
        cwd: cwd.to_string(),
        cols: 80,
        rows: 24,
        skip_permissions: true,
        model: None,
        preset: None,
        isolate_worktree: false,
        worktree_name: None,
        checkout_branch: None,
        workspace_checkout: None,
        dispatch_id: None,
        owner: 1,
    }
}

#[tokio::test]
async fn only_clis_with_a_send_check_start_in_the_assistant_folder() {
    let harness = Harness::new("assistant-folder");
    let assistant = harness.dir.join("oracle");
    std::fs::create_dir_all(&assistant).expect("assistant dir");
    // The only test in this binary, so nothing else reads the environment meanwhile.
    std::env::set_var("JUANCODE_ORACLE_DIR", &assistant);
    let inside = assistant.to_str().expect("utf8");

    for provider in [
        ProviderId::Kimi,
        ProviderId::Cursor,
        ProviderId::Antigravity,
    ] {
        let refused = harness
            .sessions
            .create(request(provider, inside))
            .expect_err("no send check, no Assistant chat");
        assert!(refused.to_string().contains("no check"), "{refused}");
        harness
            .sessions
            .create(request(provider, "/tmp"))
            .expect("elsewhere it starts as ever");
    }
    for provider in [ProviderId::Claude, ProviderId::Codex, ProviderId::Opencode] {
        harness
            .sessions
            .create(request(provider, inside))
            .expect("a checked CLI starts");
    }
}
