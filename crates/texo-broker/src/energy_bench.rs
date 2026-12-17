//! Opt-in repeatable workload; contains synthetic paths and no user journal data.
use super::agent_files::{
    Collector,
    tests::{append, native},
};
use serde_json::json;

#[tokio::test]
async fn idle_file_recovery_benchmark() {
    if std::env::var("TEXO_ENERGY_BENCHMARK").as_deref() != Ok("1") {
        return;
    }
    let root = tempfile::tempdir().unwrap();
    let workspace = root.path().join("workspace");
    std::fs::create_dir_all(&workspace).unwrap();
    for i in 0..64 {
        std::fs::create_dir_all(workspace.join(format!("project-{i}/.git"))).unwrap();
    }
    let paths: Vec<_> = (0..128)
        .map(|i| {
            workspace
                .join(format!(".work/task/project/src/file-{i}.rs"))
                .to_string_lossy()
                .into_owned()
        })
        .collect();
    append(
        &root.path().join("agents/benchmark/events.jsonl"),
        &[
            json!({"seq":1,"type":"session_started","session_id":"benchmark"}),
            json!({"seq":2,"type":"tool_requested","call_id":"p","name":"apply_patch","summary":"修改 /tmp/placeholder.rs"}),
            json!({"seq":3,"type":"tool_completed","call_id":"p","success":true,"changed_files":paths}),
        ],
    );
    let session = native("benchmark", &workspace);
    let mut collector = Collector::default();
    collector.collect(root.path(), &session).await.unwrap();
    for trial in 0..3 {
        let start = std::time::Instant::now();
        for _ in 0..30 {
            assert_eq!(
                collector
                    .collect(root.path(), &session)
                    .await
                    .unwrap()
                    .unwrap()
                    .files
                    .len(),
                128
            );
        }
        println!(
            "ENERGY_BENCH broker trial={trial} rounds=30 wall_ms={:.3}",
            start.elapsed().as_secs_f64() * 1000.0
        );
    }
}
