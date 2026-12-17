//! Opt-in APFS benchmarks. Only the synthetic fixture creates or moves files.
use super::*;
use std::time::Instant;

#[test]
#[ignore = "creates 268k temporary files on APFS"]
fn measure_standby_checkout() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let source = root.join("src");
    let data = root.join("data");
    let block = root.join("block");
    fs::create_dir(&data).unwrap();
    fs::create_dir(&block).unwrap();
    for f in 0..1000 {
        fs::write(block.join(f.to_string()), "base").unwrap();
    }
    for (project, blocks) in [93, 46, 33, 29, 16, 9, 42].into_iter().enumerate() {
        let dir = source.join(project.to_string());
        fs::create_dir_all(&dir).unwrap();
        for i in 0..blocks {
            clone_entry(&block, &dir.join(i.to_string())).unwrap();
        }
    }
    let rounds: usize = std::env::var("TEXO_BENCH_ROUNDS")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(1);
    for round in 0..rounds {
        let mut cases = if std::env::var_os("TEXO_BENCH_EARLY").is_some() {
            vec!["warming", "immediate"]
        } else {
            vec!["cold", "ready", "edit"]
        };
        let offset = round % cases.len();
        cases.rotate_left(offset);
        for case in cases {
            let pool = Arc::new(Slot::default());
            let start = Instant::now();
            let mut worker = None;
            let mut warm = Duration::ZERO;
            if case != "cold" {
                let (p, home, src) = (pool.clone(), data.clone(), source.clone());
                worker = Some(std::thread::spawn(move || {
                    p.run(&home, &src, Duration::from_secs(120))
                }));
                loop {
                    if case == "warming" && start.elapsed() >= Duration::from_millis(200) {
                        break;
                    }
                    let done = pool.worker.lock().unwrap().ready.as_ref().is_some_and(|r| {
                        let proofs = r.entries.proofs.lock().unwrap();
                        proofs.trees.len() == 7
                            && proofs
                                .trees
                                .values()
                                .all(|(_, s)| s.get().is_some_and(Option::is_some))
                    });
                    if done {
                        break;
                    }
                    assert!(
                        start.elapsed() < Duration::from_secs(100),
                        "spare unavailable"
                    );
                    std::thread::sleep(Duration::from_millis(10));
                }
                warm = start.elapsed();
            }
            let old = data.join("isolation-standby/tree/0");
            let inode = old.metadata().map(|m| m.ino()).unwrap_or_default();
            if matches!(case, "edit" | "immediate") {
                for n in 0..10 {
                    fs::write(source.join(format!("0/0/{n}")), format!("edit-{round}")).unwrap();
                }
                if case == "edit" {
                    std::thread::sleep(Duration::from_secs(5));
                }
            }
            let current_inode = old.metadata().map(|m| m.ino()).unwrap_or_default();
            let refreshed = matches!(case, "edit" | "immediate")
                && fs::read(old.join("0/0")).is_ok_and(|v| v == format!("edit-{round}").as_bytes());
            let dst = root.join("checkout");
            let t = Instant::now();
            let ready = pool.take(&source);
            super::super::create_cow_copy(&source, &dst, ready.as_ref()).unwrap();
            let elapsed = t.elapsed();
            let moved = dst.join("0").metadata().unwrap().ino();
            println!(
                "round={round} case={case} warm_ms={} checkout_ms={} refreshed={refreshed} original_inode={} reused={}",
                warm.as_millis(),
                elapsed.as_millis(),
                inode == moved,
                current_inode == moved
            );
            for n in 0..10 {
                let file = format!("0/0/{n}");
                assert_eq!(
                    fs::read(source.join(&file)).unwrap(),
                    fs::read(dst.join(file)).unwrap()
                );
            }
            fs::write(dst.join("1/0/0"), "independent").unwrap();
            assert_eq!(fs::read(source.join("1/0/0")).unwrap(), b"base");
            pool.worker.lock().unwrap().next = Some(source.clone());
            drop(ready);
            if let Some(w) = worker {
                w.join().unwrap().unwrap();
            }
            fs::remove_dir_all(dst).unwrap();
        }
    }
}

#[test]
#[ignore = "read-only: time metadata checks on two existing directory trees"]
fn measure_metadata_checks() {
    let src = PathBuf::from(std::env::var_os("TEXO_BENCH_SOURCE").unwrap());
    let peer = PathBuf::from(std::env::var_os("TEXO_BENCH_PEER").unwrap());
    let rounds: usize = std::env::var("TEXO_BENCH_ROUNDS")
        .unwrap_or_else(|_| "3".to_owned())
        .parse()
        .unwrap();
    let ready = Ready {
        source: src.clone(),
        scratch: peer.clone(),
        entries: Arc::default(),
        _lease: mpsc::channel().0,
        wake: mpsc::sync_channel(1).0,
    };
    // Independently record both existing trees. No snapshot or move is
    // performed here. Real checkout tests exercise the rename and fallback.
    super::super::copy_items(&src, &peer, None, |s, p| {
        if let (Ok(before), Ok(after)) = (stamp::source(s, None, 0), stamp(p)) {
            let seal = Seal::default();
            seal.set(Some(after)).unwrap();
            ready
                .entries
                .proofs
                .lock()
                .unwrap()
                .insert(s.file_name().unwrap().to_owned(), (before, seal));
        }
        Ok(())
    })
    .unwrap();
    let total = ready.entries.proofs.lock().unwrap().trees.len();
    assert!(total > 0);
    for round in 0..rounds {
        let hits = std::sync::atomic::AtomicUsize::new(0);
        let start = Instant::now();
        super::super::copy_items(&src, &peer, Some(&ready), |s, _| {
            if ready
                .verified_spare(s)
                .is_some_and(|(_, old, current)| old.stamp == current.stamp)
            {
                hits.fetch_add(1, Ordering::Relaxed);
            }
            Ok(())
        })
        .unwrap();
        println!(
            "round={round} elapsed_ms={} pairs={total} valid={}",
            start.elapsed().as_millis(),
            hits.load(Ordering::Relaxed)
        );
    }
}
