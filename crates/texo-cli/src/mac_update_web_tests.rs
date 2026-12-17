use super::*;
fn web_release() -> Release {
    Release {
        version_code: 2,
        version_name: "0.2.0".into(),
        build: "a".repeat(40),
        arch: arch().into(),
        url: format!(
            "{}releases/{}/texo-web-{}.zip",
            Product::Web.base(),
            "a".repeat(40),
            arch()
        ),
        sha256: "a".repeat(64),
        size: 20,
        min_system_version: "14.4".into(),
        notes: "Web fixture".into(),
    }
}
#[test]
fn products_cannot_cross_feeds_stages_archives_or_framework_roots() {
    use std::io::Write;
    let web = web_release();
    web.validate_for(Product::Web).unwrap();
    assert!(web.validate().is_err());
    let mut native = web.clone();
    native.url = format!("{}releases/{}/texo-{}.zip", Product::Native.base(), native.build, native.arch);
    native.validate().unwrap();
    assert!(native.validate_for(Product::Web).is_err());
    let temp = tempfile::tempdir().unwrap();
    let zip = temp.path().join("p.zip");
    for (root, product, other) in [
        ("texo-web.app", Product::Web, Product::Native),
        ("Texo.app", Product::Native, Product::Web),
    ] {
        let mut z = zip::ZipWriter::new(std::fs::File::create(&zip).unwrap());
        z.start_file(
            format!("{root}/Contents/Info.plist"),
            zip::write::SimpleFileOptions::default(),
        )
        .unwrap();
        z.write_all(b"fixture").unwrap();
        z.finish().unwrap();
        assert!(unpack_for(product, &zip, &temp.path().join("out")).is_ok());
        assert!(unpack_for(other, &zip, &temp.path().join("other")).is_err());
    }
    let staged = Staged {
        product: Product::Web,
        release: web,
        app: temp.path().join("texo-web.app"),
    };
    atomic_json(&temp.path().join("staged.json"), &staged).unwrap();
    assert!(read_stage(Product::Native, temp.path()).is_err());
    let mut legacy = serde_json::to_value(staged).unwrap();
    legacy.as_object_mut().unwrap().remove("product");
    assert_eq!(
        serde_json::from_value::<Staged>(legacy).unwrap().product,
        Product::Native
    );
    for case in serde_json::from_str::<Vec<serde_json::Value>>(include_str!(
        "../tests/fixtures/mac-framework-links.json"
    ))
    .unwrap()
    {
        let path = case["path"]
            .as_str()
            .unwrap()
            .replacen("Texo.app", "texo-web.app", 1);
        assert_eq!(
            framework_link_for(Product::Web, &path, case["target"].as_str().unwrap()).is_ok(),
            case["valid"].as_bool().unwrap(),
            "{case}"
        );
    }
}
#[cfg(target_os = "macos")]
fn fixture(app: &Path, bins: &Path, stub: &Path, build: &str, code: u64, core: &str) {
    let bin = app.join("Contents/Resources/app/bin");
    let native = app.join("Contents/Resources/app/native/Texo.app");
    std::fs::create_dir_all(&bin).unwrap();
    std::fs::create_dir_all(app.join("Contents/MacOS")).unwrap();
    std::fs::create_dir_all(native.join("Contents/MacOS")).unwrap();
    std::fs::copy(stub, app.join(Product::Web.main())).unwrap();
    for name in ["texo"] {
        std::fs::copy(bins.join(name), bin.join(name)).unwrap();
    }
    std::fs::copy(stub, bin.join("texo-agent")).unwrap();
    std::fs::copy(stub, native.join("Contents/MacOS/TexoApp")).unwrap();
    std::fs::copy(stub, native.join("Contents/MacOS/texo-agent")).unwrap();
    std::fs::write(app.join("Contents/Info.plist"),format!(r#"<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>org.coai.texo.web</string><key>TexoUpdateProduct</key><string>org.coai.texo.web</string><key>CFBundleExecutable</key><string>texo-web</string><key>CFBundleVersion</key><string>{build}</string><key>TexoVersionCode</key><integer>{code}</integer><key>TexoCoreBuildSHA</key><string>{core}</string></dict></plist>"#)).unwrap();
    std::fs::write(native.join("Contents/Info.plist"),format!(r#"<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>org.coai.texo.web.business</string><key>CFBundleExecutable</key><string>TexoApp</string><key>TexoCoreBuildSHA</key><string>{core}</string></dict></plist>"#)).unwrap();
    for code in [native.join("Contents/MacOS/texo-agent"), native.clone()] {
        run(Command::new("/usr/bin/codesign")
            .args(["--force", "--sign", "-"])
            .arg(code))
        .unwrap();
    }
    run(Command::new("/usr/bin/codesign")
        .args(["--force", "--deep", "--sign", "-"])
        .arg(app))
    .unwrap();
}
#[cfg(target_os = "macos")]
#[test]
fn signed_web_package_requires_product_main_instead_of_electron_runtime_name() {
    let temp = tempfile::tempdir().unwrap();
    let bins = temp.path().join("bins");
    let c = temp.path().join("stub.c");
    let stub = temp.path().join("stub");
    std::fs::write(&c, "int main(void) { return 0; }\n").unwrap();
    run(Command::new("/usr/bin/clang")
        .args(["-arch", arch(), "-mmacosx-version-min=14.4"])
        .arg(&c)
        .arg("-o")
        .arg(&stub))
    .unwrap();
    std::fs::create_dir_all(&bins).unwrap();
    for name in ["texo"] {
        std::fs::copy(&stub, bins.join(name)).unwrap();
    }
    let app = temp.path().join(Product::Web.bundle());
    let release = web_release();
    fixture(
        &app,
        &bins,
        &stub,
        &release.build,
        release.version_code,
        &"b".repeat(40),
    );
    validate_app_for(Product::Web, &app, &release).unwrap();
    std::fs::rename(
        app.join(Product::Web.main()),
        app.join("Contents/MacOS/Electron"),
    )
    .unwrap();
    run(Command::new("/usr/libexec/PlistBuddy")
        .args(["-c", "Set :CFBundleExecutable Electron"])
        .arg(app.join("Contents/Info.plist")))
    .unwrap();
    run(Command::new("/usr/bin/codesign")
        .args(["--force", "--sign", "-"])
        .arg(&app))
    .unwrap();
    run(Command::new("/usr/bin/codesign")
        .args(["--verify", "--deep", "--strict"])
        .arg(&app))
    .unwrap();
    assert!(validate_app_for(Product::Web, &app, &release).is_err());
}
#[cfg(target_os = "macos")]
#[test]
fn web_package_signer_policy_rejects_adhoc_and_foreign_nested_team() {
    let temp = tempfile::tempdir().unwrap();
    let bins = temp.path().join("bins");
    let c = temp.path().join("stub.c");
    let stub = temp.path().join("stub");
    std::fs::write(&c, "int main(void) { return 0; }\n").unwrap();
    run(Command::new("/usr/bin/clang")
        .args(["-arch", arch(), "-mmacosx-version-min=14.4"])
        .arg(&c)
        .arg("-o")
        .arg(&stub))
    .unwrap();
    std::fs::create_dir_all(&bins).unwrap();
    std::fs::copy(&stub, bins.join("texo")).unwrap();
    let app = temp.path().join(Product::Web.bundle());
    let release = web_release();
    fixture(
        &app,
        &bins,
        &stub,
        &release.build,
        release.version_code,
        &"b".repeat(40),
    );
    let official_policy = SignerPolicy::DeveloperId {
        team_id: OFFICIAL_TEAM_ID.into(),
    };
    assert!(
        validate_app_for_with_policy(Product::Web, &app, &release, &official_policy).is_err()
    );

    let legal_details = CodesignDetails {
        adhoc: false,
        team_id: Some(OFFICIAL_TEAM_ID.into()),
        authorities: vec![
            format!("Developer ID Application: Bizhi XIAO ({OFFICIAL_TEAM_ID})"),
            "Developer ID Certification Authority".into(),
            "Apple Root CA".into(),
        ],
    };
    let foreign_details = CodesignDetails {
        adhoc: false,
        team_id: Some("FOREIGN123".into()),
        authorities: vec![
            "Developer ID Application: Foreign Inc (FOREIGN123)".into(),
            "Developer ID Certification Authority".into(),
            "Apple Root CA".into(),
        ],
    };
    // Both outer Web app and nested Texo.app pass with matching official Team ID.
    let mut checked = Vec::new();
    validate_app_for_with_verifier(Product::Web, &app, &release, |target, deep| {
        checked.push((target.to_path_buf(), deep));
        verify_bundle_signature_with(
            target,
            deep,
            &official_policy,
            |_p, _d, _req| Ok(()),
            |_p| Ok(legal_details.clone()),
        )
    })
    .unwrap();
    assert_eq!(checked.len(), 2);
    assert!(checked[0].1);
    assert!(!checked[1].1);

    // Foreign Team ID on the nested native app must be rejected even when outer passes.
    let err = validate_app_for_with_verifier(Product::Web, &app, &release, |target, deep| {
        let details = if deep {
            legal_details.clone()
        } else {
            foreign_details.clone()
        };
        verify_bundle_signature_with(
            target,
            deep,
            &official_policy,
            |_p, _d, _req| Ok(()),
            |_p| Ok(details),
        )
    })
    .unwrap_err();
    assert!(
        err.to_string().contains("TeamIdentifier mismatch"),
        "expected nested foreign team rejection, got: {err}"
    );
}
fn binding(stage: &Path, request: &str) -> web_journal::Binding {
    web_journal::Binding {
        format: 1,
        product: Product::Web,
        request: request.into(),
        stage: stage.to_path_buf(),
        target: stage.join("target.app"),
        release: web_release(),
        wait_pid: Some(10),
        relaunch: false,
        relaunch_if_running: false,
        retry_of: None,
    }
}
#[test]
fn journal_binds_uuid_target_options_payload_and_keeps_terminal_immutable() {
    let temp = tempfile::tempdir().unwrap();
    let b = binding(temp.path(), "11111111-1111-4111-8111-111111111111");
    let lock = web_journal::admission_lock(temp.path()).unwrap();
    assert!(web_journal::reserve(&b).unwrap());
    assert!(!web_journal::reserve(&b).unwrap());
    for change in 0..6 {
        let mut other = b.clone();
        match change {
            0 => other.target = temp.path().join("other.app"),
            1 => other.wait_pid = None,
            2 => other.relaunch = true,
            3 => other.release.notes.push_str("changed"),
            4 => other.release.sha256 = "b".repeat(64),
            _ => other.retry_of = Some("another".into()),
        };
        assert!(web_journal::reserve(&other).is_err());
    }
    let mut foreign = b.clone();
    foreign.request = "22222222-2222-4222-8222-222222222222".into();
    assert!(web_journal::reserve(&foreign).is_err());
    drop(lock);
    assert!(web_journal::claim(&b).unwrap());
    assert!(!web_journal::claim(&b).unwrap());
    let failed: Result<()> = Err(anyhow::anyhow!("definite failure"));
    web_journal::finish(&b, &failed).unwrap();
    let original = web_journal::projection(&b).unwrap();
    assert!(web_journal::finish(&b, &Ok(())).is_err());
    assert_eq!(web_journal::projection(&b).unwrap(), original);
    let lock = web_journal::admission_lock(temp.path()).unwrap();
    foreign.retry_of = Some(b.request.clone());
    assert!(web_journal::reserve(&foreign).unwrap());
    drop(lock);
    assert_eq!(web_journal::projection(&b).unwrap(), original);
    assert!(web_journal::claim(&foreign).unwrap());
    web_journal::finish(&foreign, &Ok(())).unwrap();
    assert_eq!(
        web_journal::projection(&foreign).unwrap()["status"],
        "succeeded"
    );
}
#[test]
fn durable_claim_is_exclusive_and_death_never_authorizes_replay_or_new_uuid() {
    let temp = tempfile::tempdir().unwrap();
    let b = binding(temp.path(), "33333333-3333-4333-8333-333333333333");
    web_journal::reserve(&b).unwrap();
    let handles: Vec<_> = (0..8)
        .map(|_| {
            let b = b.clone();
            std::thread::spawn(move || web_journal::claim(&b).unwrap())
        })
        .collect();
    assert_eq!(
        handles
            .into_iter()
            .map(|h| h.join().unwrap())
            .filter(|claimed| *claimed)
            .count(),
        1
    );
    assert_eq!(web_journal::projection(&b).unwrap()["status"], "accepted");
    assert!(!web_journal::claim(&b).unwrap());
    let mut retry = b.clone();
    retry.request = "44444444-4444-4444-8444-444444444444".into();
    retry.retry_of = Some(b.request.clone());
    assert!(web_journal::reserve(&retry).is_err());
}
#[test]
fn fd_admission_releases_with_owner_and_legacy_receipts_are_only_rejected() {
    let temp = tempfile::tempdir().unwrap();
    let lock = web_journal::admission_lock(temp.path()).unwrap();
    assert!(web_journal::admission_lock(temp.path()).is_err());
    drop(lock);
    assert!(web_journal::admission_lock(temp.path()).is_ok());
    let path = temp.path().join("install.json");
    let bytes = br#"{"status":"accepted","request":"old","product":"org.coai.texo.web"}"#;
    std::fs::write(&path, bytes).unwrap();
    assert!(web_journal::latest(temp.path()).is_err());
    assert_eq!(std::fs::read(path).unwrap(), bytes);
}
#[test]
fn lost_pointer_cannot_hide_original_reservation_or_authorize_replay() {
    let temp = tempfile::tempdir().unwrap();
    let b = binding(temp.path(), "55555555-5555-4555-8555-555555555555");
    web_journal::reserve(&b).unwrap();
    std::fs::remove_file(temp.path().join("install.json")).unwrap();
    assert_eq!(
        web_journal::latest(temp.path()).unwrap().as_deref(),
        Some(b.request.as_str())
    );
    let mut foreign = b.clone();
    foreign.request = "66666666-6666-4666-8666-666666666666".into();
    assert!(web_journal::reserve(&foreign).is_err());
    assert_eq!(web_journal::projection(&b).unwrap()["status"], "accepted");
}
#[cfg(target_os = "macos")]
fn install_command(
    target: &Path,
    stage: &Path,
    request: &str,
    pid: Option<u32>,
    retry: Option<&str>,
) -> Command {
    let mut c = Command::new(target.join(Product::Web.cli()));
    c.args(["update", "--product", "web", "install", "--stage"])
        .arg(stage)
        .args(["--request", request]);
    if let Some(pid) = pid {
        c.arg("--wait-pid").arg(pid.to_string());
    }
    if let Some(previous) = retry {
        c.args(["--retry-of", previous]);
    }
    c
}
#[cfg(target_os = "macos")]
fn apply_command(helper: &Path, b: &web_journal::Binding) -> Command {
    let mut c = Command::new(helper);
    c.args(["update", "--product", "web", "apply", "--stage"])
        .arg(&b.stage)
        .arg("--target")
        .arg(&b.target)
        .arg("--receipt")
        .arg(web_journal::binding_path(b).unwrap());
    if let Some(pid) = b.wait_pid {
        c.arg("--wait-pid").arg(pid.to_string());
    }
    if b.relaunch {
        c.arg("--relaunch");
    }
    c
}
#[cfg(target_os = "macos")]
async fn terminal(b: &web_journal::Binding) -> serde_json::Value {
    for _ in 0..500 {
        let v = web_journal::projection(b).unwrap();
        if v["status"] != "accepted" {
            return v;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    panic!("actual detached helper did not publish terminal result");
}
/// Real signing/layout, loopback and actual CLI install/helper behavior. Tiny
/// unopened Mach-O GUI/agent fixtures do not substitute the actual CLI/broker.
#[tokio::test]
#[cfg(target_os = "macos")]
#[ignore = "requires explicit private root and this source's actual Core trio"]
async fn private_signed_web_install_and_rollback() {
    let root = PathBuf::from(std::env::var("TEXO_WEB_UPDATE_FIXTURE_ROOT").unwrap())
        .canonicalize()
        .unwrap();
    let bins = PathBuf::from(std::env::var("TEXO_WEB_UPDATE_FIXTURE_BINS").unwrap())
        .canonicalize()
        .unwrap();
    assert!(
        root.to_string_lossy()
            .contains("webui-update-xshzc3/diagnostics/")
    );
    assert!(texo_proto::paths::root().starts_with(&root));
    let kept = tempfile::tempdir_in(&root).unwrap().keep();
    let temp = kept.as_path();
    let stub = temp.join("fixture-main");
    let c = temp.join("main.c");
    std::fs::write(&c,"#include <unistd.h>\n#include <string.h>\nint main(int argc,char**argv){if(argc>1&&!strcmp(argv[1],\"hold\"))sleep(90);return 0;}\n").unwrap();
    run(Command::new("/usr/bin/clang").arg("-o").arg(&stub).arg(c)).unwrap();
    struct Stop(PathBuf);
    impl Drop for Stop {
        fn drop(&mut self) {
            let _ = Command::new(self.0.join(Product::Web.cli()))
                .arg("broker-stop")
                .output();
        }
    }
    struct Dummy(std::process::Child);
    impl Drop for Dummy {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
    let target = temp.join("target.app");
    let _stop = Stop(target.clone());
    fixture(
        &target,
        &bins,
        &stub,
        &"b".repeat(40),
        1,
        texo_proto::BUILD_SHA,
    );
    let mut installed = "b".repeat(40);
    for index in 2..=4 {
        let mut release = web_release();
        release.version_code = index;
        release.build = format!("{index:x}{:039x}", rand::random::<u128>());
        release.url = format!(
            "{}releases/{}/texo-web-{}.zip",
            Product::Web.base(),
            release.build,
            release.arch
        );
        let stage = web_root().join(&release.build);
        std::fs::create_dir_all(&stage).unwrap();
        let source = stage.join("source").join(Product::Web.bundle());
        let core = if index == 3 {
            "c".repeat(40)
        } else {
            texo_proto::BUILD_SHA.into()
        };
        fixture(&source, &bins, &stub, &release.build, index, &core);
        let zip = stage.join("source.zip");
        run(Command::new("/usr/bin/ditto")
            .args(["-c", "-k", "--sequesterRsrc", "--keepParent"])
            .arg(&source)
            .arg(&zip))
        .unwrap();
        release.size = zip.metadata().unwrap().len();
        release.sha256 = hash(&zip).unwrap();
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let bytes = std::fs::read(&zip).unwrap();
        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut req = [0; 4096];
            stream.read(&mut req).await.unwrap();
            stream
                .write_all(
                    format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        bytes.len()
                    )
                    .as_bytes(),
                )
                .await
                .unwrap();
            stream.write_all(&bytes).await.unwrap();
        });
        download_at_for(
            Product::Web,
            &release,
            &stage,
            &format!("http://{address}/fixture.zip"),
        )
        .await
        .unwrap();
        server.await.unwrap();
        let app = unpack_for(
            Product::Web,
            &stage.join("package.zip"),
            &stage.join("unpacked"),
        )
        .unwrap();
        validate_app_for(Product::Web, &app, &release).unwrap();
        assert!(validate_app(&app, &release).is_err());
        atomic_json(
            &stage.join("staged.json"),
            &Staged {
                product: Product::Web,
                release: release.clone(),
                app,
            },
        )
        .unwrap();
        let request = format!("12345678-1234-4321-9876-{index:012x}");
        let mut dummy = if index != 3 {
            Some(Dummy(
                Command::new(target.join(Product::Web.main()))
                    .arg("hold")
                    .stdin(Stdio::null())
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .spawn()
                    .unwrap(),
            ))
        } else {
            None
        };
        let pid = dummy.as_ref().map(|d| d.0.id());
        let output = install_command(&target, &stage, &request, pid, None)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        let accepted: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(accepted["request"], request);
        let b = web_journal::read(&stage, &request).unwrap();
        let dir = web_journal::binding_path(&b)
            .unwrap()
            .parent()
            .unwrap()
            .to_path_buf();
        let helper = dir.join("installer-texo");
        for _ in 0..200 {
            if dir.join("apply.claim").exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        assert!(dir.join("apply.claim").exists());
        if index != 3 {
            // Same helper twice while the original waits for this private dummy
            // Main: no extra claimant, terminal failure or target lock attempt.
            let a = apply_command(&helper, &b)
                .stdout(Stdio::piped())
                .stderr(Stdio::piped())
                .spawn()
                .unwrap();
            let z = apply_command(&helper, &b)
                .stdout(Stdio::piped())
                .stderr(Stdio::piped())
                .spawn()
                .unwrap();
            for child in [a, z] {
                let output = child.wait_with_output().unwrap();
                assert!(output.status.success());
                assert_eq!(
                    serde_json::from_slice::<serde_json::Value>(&output.stdout).unwrap()["status"],
                    "accepted"
                );
            }
            assert!(!dir.join("result.json").exists());
            let mut changed = b.clone();
            changed.wait_pid = None;
            assert!(
                !apply_command(&helper, &changed)
                    .output()
                    .unwrap()
                    .status
                    .success()
            );
            changed = b.clone();
            changed.relaunch = true;
            assert!(
                !apply_command(&helper, &changed)
                    .output()
                    .unwrap()
                    .status
                    .success()
            );
            changed = b.clone();
            changed.target = temp.join("foreign.app");
            assert!(
                !apply_command(&helper, &changed)
                    .output()
                    .unwrap()
                    .status
                    .success()
            );
            assert!(!dir.join("result.json").exists());
        }
        if index == 4 {
            let claim: serde_json::Value =
                serde_json::from_slice(&std::fs::read(dir.join("apply.claim")).unwrap()).unwrap();
            let helper_pid = claim["pid"].as_i64().unwrap();
            rustix::process::kill_process(
                rustix::process::Pid::from_raw(helper_pid as i32).unwrap(),
                rustix::process::Signal::KILL,
            )
            .unwrap();
            let output = apply_command(&helper, &b).output().unwrap();
            assert!(output.status.success());
            assert_eq!(
                serde_json::from_slice::<serde_json::Value>(&output.stdout).unwrap()["status"],
                "accepted"
            );
            assert!(
                !install_command(
                    &target,
                    &stage,
                    "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
                    pid,
                    Some(&request)
                )
                .output()
                .unwrap()
                .status
                .success()
            );
            assert!(!dir.join("result.json").exists());
            assert_eq!(plist(&target, "CFBundleVersion").unwrap(), installed);
            drop(dummy.take());
            println!(
                "JOURNAL_FIXTURE {}",
                serde_json::json!({"case":"crashed_claim_unknown","request":request,"duplicateHelperQueryOnly":true,"newUUIDRejected":true,"targetUnchanged":true})
            );
            continue;
        }
        drop(dummy.take());
        let receipt = terminal(&b).await;
        assert_eq!(
            receipt["status"],
            if index == 2 { "succeeded" } else { "failed" }
        );
        let original = std::fs::read(dir.join("result.json")).unwrap();
        if index == 2 {
            installed = release.build.clone();
        }
        let repeat = install_command(&target, &stage, &request, pid, None)
            .output()
            .unwrap();
        assert!(repeat.status.success());
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&repeat.stdout).unwrap(),
            receipt
        );
        assert!(
            !install_command(
                &target,
                &stage,
                "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
                pid,
                None
            )
            .output()
            .unwrap()
            .status
            .success()
        );
        assert!(
            !install_command(&target, &stage, &request, Some(999999), None)
                .output()
                .unwrap()
                .status
                .success()
        );
        let mut changed = install_command(&target, &stage, &request, pid, None);
        changed.arg("--relaunch");
        assert!(!changed.output().unwrap().status.success());
        if index == 2 {
            let other = temp.join("changed-target.app");
            run(Command::new("/usr/bin/ditto").arg(&target).arg(&other)).unwrap();
            assert!(
                !install_command(&other, &stage, &request, pid, None)
                    .output()
                    .unwrap()
                    .status
                    .success()
            );
        }
        let stage_bytes = std::fs::read(stage.join("staged.json")).unwrap();
        let mut payload: serde_json::Value = serde_json::from_slice(&stage_bytes).unwrap();
        payload["release"]["notes"] = "changed payload".into();
        atomic_json(&stage.join("staged.json"), &payload).unwrap();
        assert!(
            !install_command(&target, &stage, &request, pid, None)
                .output()
                .unwrap()
                .status
                .success()
        );
        assert!(
            !apply_command(&helper, &b)
                .output()
                .unwrap()
                .status
                .success()
        );
        std::fs::write(stage.join("staged.json"), stage_bytes).unwrap();
        assert_eq!(std::fs::read(dir.join("result.json")).unwrap(), original);
        if index == 3 {
            assert!(receipt["error"].as_str().unwrap().contains("restored the previous version"));
            let retry = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
            let output = install_command(&target, &stage, retry, None, Some(&request))
                .output()
                .unwrap();
            assert!(
                output.status.success(),
                "{}",
                String::from_utf8_lossy(&output.stderr)
            );
            let rb = web_journal::read(&stage, retry).unwrap();
            assert_eq!(rb.retry_of.as_deref(), Some(request.as_str()));
            let retry_result = terminal(&rb).await;
            assert_eq!(retry_result["status"], "failed");
            assert_eq!(std::fs::read(dir.join("result.json")).unwrap(), original);
            let output = Command::new(target.join(Product::Web.cli()))
                .args(["update", "--product", "web", "status", "--stage"])
                .arg(&stage)
                .args(["--request", &request])
                .output()
                .unwrap();
            assert!(output.status.success());
            assert_eq!(
                serde_json::from_slice::<serde_json::Value>(&output.stdout).unwrap()["installation"],
                receipt
            );
        }
        assert_eq!(plist(&target, "CFBundleVersion").unwrap(), installed);
        println!(
            "JOURNAL_FIXTURE {}",
            serde_json::json!({"case":if index==2{"concurrent_helper_and_binding"}else{"rollback_and_explicit_new_uuid_retry"},"actualCore":texo_proto::BUILD_SHA,"receipt":receipt,"targetBuild":installed,"oldTerminalUnchanged":true,"guiOpened":false})
        );
    }
}
