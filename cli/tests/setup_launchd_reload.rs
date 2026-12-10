#![cfg(unix)]

// Exercises the launchd reload helper embedded in setup.mjs with a fake clock
// and fake launchctl results, so the timing cases run on any platform.

use std::process::Command;

const SETUP: &str = include_str!("../src/setup.mjs");

fn helper() -> &'static str {
    let start = SETUP
        .find("// BEGIN launchd-reload")
        .expect("setup.mjs has the launchd-reload helper");
    let end = SETUP
        .find("// END launchd-reload")
        .expect("setup.mjs ends the launchd-reload helper");
    &SETUP[start..end]
}

#[test]
fn launchd_reload_waits_for_the_label_and_retries_status_five_once() {
    let script = format!(
        r#"{helper}
const cases = {{
  // Label leaves the domain after three polls; one bootstrap succeeds, then kickstart runs.
  waitsThenBootstraps: {{ reload: true, loadedPolls: 3, statuses: [0] }},
  // Label never leaves; fail clearly without bootstrapping or kickstarting.
  neverLeaves: {{ reload: true, loadedPolls: Infinity, statuses: [0] }},
  // Status 5 once after the label is gone; the single retry succeeds, then kickstart runs.
  retriesFiveOnce: {{ reload: true, loadedPolls: 0, statuses: [5, 0] }},
  // Status 5 twice; fail after exactly one retry without kickstarting.
  failsAfterOneRetry: {{ reload: true, loadedPolls: 0, statuses: [5, 5] }},
  // Any other failure is not retried and does not kickstart.
  otherStatusNotRetried: {{ reload: true, loadedPolls: 0, statuses: [1] }},
  // Fresh install: no bootout and no wait, bootstrap then kickstart.
  freshInstall: {{ reload: false, loadedPolls: Infinity, statuses: [0] }},
  // Fresh install: status 5 is not retried and does not kickstart.
  freshInstallFiveNotRetried: {{ reload: false, loadedPolls: 0, statuses: [5, 0] }},
  // Unreadable launchctl state stops setup before any bootstrap or kickstart.
  unreadableState: {{ reload: true, loadedPolls: 0, statuses: [0], loadedThrows: true }},
  // Kickstart failure after bootstrap propagates cleanly.
  kickstartFails: {{ reload: true, loadedPolls: 0, statuses: [0], kickstartThrows: true }},
}};
const results = {{}};
for (const [name, spec] of Object.entries(cases)) {{
  let clock = 0, polls = 0, bootouts = 0, bootstraps = 0, kickstarts = 0, error = null;
  const events = [];
  try {{
    bootstrapLaunchd({{
      target: 'gui/501/com.tightbeam.chat',
      reload: spec.reload,
      bootout: () => {{ bootouts += 1; events.push('bootout'); }},
      loaded: () => {{ if (spec.loadedThrows) throw new Error('Could not read launchctl state for gui/501/com.tightbeam.chat (status 1).'); return polls++ < spec.loadedPolls; }},
      bootstrap: () => {{ const status = spec.statuses[bootstraps] ?? 0; bootstraps += 1; events.push('bootstrap'); return {{ status, stderr: status ? 'Bootstrap failed: ' + status : '' }}; }},
      kickstart: () => {{ kickstarts += 1; events.push('kickstart'); if (spec.kickstartThrows) throw new Error('launchctl failed: exit status 3'); }},
      sleep: (ms) => {{ clock += ms; }},
      now: () => clock,
    }});
  }} catch (caught) {{ error = caught.message; }}
  results[name] = {{ bootouts, bootstraps, kickstarts, events, waitedMs: clock, error }};
}}
console.log(JSON.stringify(results));
"#,
        helper = helper()
    );
    let output = Command::new("node")
        .args(["--input-type=module", "-e", &script])
        .output()
        .expect("setup tests require Node");
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let results: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    let case = |name: &str| &results[name];

    assert_eq!(case("waitsThenBootstraps")["bootouts"], 1);
    assert_eq!(case("waitsThenBootstraps")["bootstraps"], 1);
    assert_eq!(case("waitsThenBootstraps")["kickstarts"], 1);
    assert_eq!(
        case("waitsThenBootstraps")["events"],
        serde_json::json!(["bootout", "bootstrap", "kickstart"])
    );
    assert_eq!(case("waitsThenBootstraps")["waitedMs"], 750);
    assert!(case("waitsThenBootstraps")["error"].is_null());

    assert_eq!(case("neverLeaves")["bootstraps"], 0);
    assert_eq!(case("neverLeaves")["kickstarts"], 0);
    assert!(case("neverLeaves")["waitedMs"].as_u64().unwrap() >= 30_000);
    assert!(case("neverLeaves")["error"]
        .as_str()
        .unwrap()
        .contains("still had gui/501/com.tightbeam.chat loaded 30 s after bootout"));

    assert_eq!(case("retriesFiveOnce")["bootstraps"], 2);
    assert_eq!(case("retriesFiveOnce")["kickstarts"], 1);
    assert_eq!(
        case("retriesFiveOnce")["events"],
        serde_json::json!(["bootout", "bootstrap", "bootstrap", "kickstart"])
    );
    assert!(case("retriesFiveOnce")["error"].is_null());

    assert_eq!(case("failsAfterOneRetry")["bootstraps"], 2);
    assert_eq!(case("failsAfterOneRetry")["kickstarts"], 0);
    assert!(case("failsAfterOneRetry")["error"]
        .as_str()
        .unwrap()
        .contains("bootstrap of gui/501/com.tightbeam.chat failed with status 5"));

    assert_eq!(case("otherStatusNotRetried")["bootstraps"], 1);
    assert_eq!(case("otherStatusNotRetried")["kickstarts"], 0);
    assert!(case("otherStatusNotRetried")["error"]
        .as_str()
        .unwrap()
        .contains("failed with status 1"));

    assert_eq!(case("freshInstall")["bootouts"], 0);
    assert_eq!(case("freshInstall")["bootstraps"], 1);
    assert_eq!(case("freshInstall")["kickstarts"], 1);
    assert_eq!(
        case("freshInstall")["events"],
        serde_json::json!(["bootstrap", "kickstart"])
    );
    assert_eq!(case("freshInstall")["waitedMs"], 0);
    assert!(case("freshInstall")["error"].is_null());

    assert_eq!(case("freshInstallFiveNotRetried")["bootstraps"], 1);
    assert_eq!(case("freshInstallFiveNotRetried")["kickstarts"], 0);
    assert!(case("freshInstallFiveNotRetried")["error"]
        .as_str()
        .unwrap()
        .contains("failed with status 5"));

    assert_eq!(case("unreadableState")["bootstraps"], 0);
    assert_eq!(case("unreadableState")["kickstarts"], 0);
    assert!(case("unreadableState")["error"]
        .as_str()
        .unwrap()
        .contains("Could not read launchctl state"));

    assert_eq!(case("kickstartFails")["bootstraps"], 1);
    assert_eq!(case("kickstartFails")["kickstarts"], 1);
    assert!(case("kickstartFails")["error"]
        .as_str()
        .unwrap()
        .contains("launchctl failed: exit status 3"));
}

#[test]
fn macos_setup_kickstarts_services_after_bootstrap() {
    let output = Command::new("node")
        .arg(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/tests/setup_launchd_kickstart.mjs"
        ))
        .output()
        .expect("setup tests require Node");
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
}
