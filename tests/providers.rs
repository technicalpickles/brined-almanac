use std::collections::HashMap;
use std::path::Path;

use brined_almanac::providers::bugsink_reader_from;
use brined_almanac::providers::{
    Choice, IssuesSide, TasksSide, alerts_client_from, choose, open_nodes_from, startup_line,
    tiers_from,
};
use brined_almanac::tiers::Tier;
use brined_almanac::workflows::bugsink_issues::{BugsinkReader, Destination};
use taskchampion::{ServerConfig, Uuid};

const CLIENT_ID: &str = "6f1d2c3b-4a5e-4f60-8172-839a4b5c6d7e";

fn with(pairs: &[(&'static str, &'static str)]) -> Result<Choice, String> {
    let map: HashMap<&str, &str> = pairs.iter().copied().collect();
    choose(|k| map.get(k).map(|v| v.to_string()))
}

fn taskchampion() -> Vec<(&'static str, &'static str)> {
    vec![
        ("TASKCHAMPION_SYNC_URL", "https://sync.example.test"),
        ("TASKCHAMPION_CLIENT_ID", CLIENT_ID),
        ("TASKCHAMPION_ENCRYPTION_SECRET", "s3cret-as-stored"),
        ("TASKCHAMPION_REPLICA_DIR", "/some/dir"),
    ]
}

fn without(
    mut pairs: Vec<(&'static str, &'static str)>,
    key: &str,
) -> Vec<(&'static str, &'static str)> {
    pairs.retain(|(k, _)| *k != key);
    pairs
}

#[test]
fn no_database_means_store_required_for_both_sides() {
    let mut env = taskchampion();
    env.push(("GITHUB_TOKEN", "a-token"));
    assert!(matches!(with(&env).unwrap(), Choice::StoreRequired));
}

#[test]
fn no_sync_url_means_log_on_the_tasks_side() {
    let choice = with(&[
        ("DATABASE_URL", "postgres://db"),
        ("GITHUB_TOKEN", "a-token"),
    ])
    .unwrap();
    assert!(matches!(
        choice,
        Choice::Route { issues: IssuesSide::Github { token }, tasks: TasksSide::Log } if token == "a-token"
    ));
}

#[test]
fn no_token_means_log_on_the_issues_side() {
    let mut env = taskchampion();
    env.push(("DATABASE_URL", "postgres://db"));
    assert!(matches!(
        with(&env).unwrap(),
        Choice::Route {
            issues: IssuesSide::Log,
            tasks: TasksSide::Taskwarrior(_)
        }
    ));
}

#[test]
fn a_full_configuration_builds_both() {
    let mut env = taskchampion();
    env.push(("DATABASE_URL", "postgres://db"));
    env.push(("GITHUB_TOKEN", "a-token"));
    let Choice::Route {
        issues,
        tasks: TasksSide::Taskwarrior(config),
    } = with(&env).unwrap()
    else {
        panic!("expected a route with a taskwarrior tasks side");
    };
    assert!(matches!(issues, IssuesSide::Github { token } if token == "a-token"));
    assert_eq!(config.replica_dir, Path::new("/some/dir"));
    let expected_id: Uuid = CLIENT_ID.parse().unwrap();
    assert!(matches!(
        config.server,
        ServerConfig::Remote { url, client_id, encryption_secret }
            if url == "https://sync.example.test"
                && client_id == expected_id
                && encryption_secret == b"s3cret-as-stored".to_vec()
    ));
}

#[test]
fn a_url_without_a_client_id_is_an_error_naming_it() {
    let err = with(&without(taskchampion(), "TASKCHAMPION_CLIENT_ID")).unwrap_err();
    assert!(err.contains("TASKCHAMPION_CLIENT_ID"));
    assert!(!err.contains("s3cret"));
}

#[test]
fn a_url_without_a_secret_is_an_error_naming_it() {
    let err = with(&without(taskchampion(), "TASKCHAMPION_ENCRYPTION_SECRET")).unwrap_err();
    assert!(err.contains("TASKCHAMPION_ENCRYPTION_SECRET"));
}

#[test]
fn a_client_id_that_is_not_a_uuid_is_an_error_naming_it() {
    let mut env = without(taskchampion(), "TASKCHAMPION_CLIENT_ID");
    env.push(("TASKCHAMPION_CLIENT_ID", "not-a-uuid"));
    let err = with(&env).unwrap_err();
    assert!(err.contains("TASKCHAMPION_CLIENT_ID"));
    assert!(!err.contains("not-a-uuid"));
    assert!(!err.contains("s3cret"));
}

#[test]
fn the_replica_dir_defaults() {
    let mut env = without(taskchampion(), "TASKCHAMPION_REPLICA_DIR");
    env.push(("DATABASE_URL", "postgres://db"));
    let Choice::Route {
        tasks: TasksSide::Taskwarrior(config),
        ..
    } = with(&env).unwrap()
    else {
        panic!("expected a route with a taskwarrior tasks side");
    };
    assert_eq!(
        config.replica_dir,
        Path::new("/var/lib/brined-almanac/taskchampion")
    );
}

#[test]
fn a_client_id_without_a_url_is_an_error_naming_both() {
    let err = with(&without(taskchampion(), "TASKCHAMPION_SYNC_URL")).unwrap_err();
    assert_eq!(
        err,
        "TASKCHAMPION_CLIENT_ID is set but TASKCHAMPION_SYNC_URL is not"
    );
}

#[test]
fn a_token_without_a_database_or_tasks_means_store_required() {
    assert!(matches!(
        with(&[("GITHUB_TOKEN", "a-token")]).unwrap(),
        Choice::StoreRequired
    ));
}

#[test]
fn nothing_set_prints_both_sides() {
    assert!(matches!(
        with(&[]).unwrap(),
        Choice::Route {
            issues: IssuesSide::Log,
            tasks: TasksSide::Log
        }
    ));
}

#[test]
fn an_empty_github_token_means_log_on_the_issues_side() {
    let choice = with(&[("GITHUB_TOKEN", "")]).unwrap();
    let Choice::Route { issues, .. } = choice else {
        panic!("expected a route");
    };
    assert!(matches!(issues, IssuesSide::Log));
}

#[test]
fn an_empty_sync_url_is_not_set() {
    let mut env = without(taskchampion(), "TASKCHAMPION_SYNC_URL");
    env.push(("TASKCHAMPION_SYNC_URL", ""));
    let err = with(&env).unwrap_err();
    assert!(err.contains("TASKCHAMPION_SYNC_URL"), "{err}");
}

#[test]
fn an_empty_secret_is_not_set() {
    let mut env = without(taskchampion(), "TASKCHAMPION_ENCRYPTION_SECRET");
    env.push(("TASKCHAMPION_ENCRYPTION_SECRET", ""));
    let err = with(&env).unwrap_err();
    assert!(err.contains("TASKCHAMPION_ENCRYPTION_SECRET"), "{err}");
}

fn tiers_with(local: Option<&'static str>) -> Result<brined_almanac::tiers::Tiers, String> {
    tiers_from(|k| {
        (k == "LOCAL_TIERS")
            .then(|| local.map(str::to_string))
            .flatten()
    })
}

fn watches_dotfiles(tiers: &brined_almanac::tiers::Tiers) -> bool {
    tiers
        .watched(&[
            Tier::Active,
            Tier::Deployed,
            Tier::Maintained,
            Tier::Dormant,
        ])
        .iter()
        .any(|slug| slug.to_string() == "technicalpickles/dotfiles")
}

#[test]
fn tiers_from_unset_loads_public_only() {
    assert!(watches_dotfiles(&tiers_with(None).unwrap()));
}

#[test]
fn tiers_from_an_empty_value_loads_public_only() {
    assert!(watches_dotfiles(&tiers_with(Some("")).unwrap()));
}

#[test]
fn tiers_from_a_missing_path_is_an_error() {
    let err = tiers_with(Some("/no/such/tiers.toml")).err().unwrap();
    assert!(err.contains("LOCAL_TIERS"), "{err}");
    assert!(err.contains("/no/such/tiers.toml"), "{err}");
}

#[test]
fn alerts_client_absent_without_a_token() {
    assert!(alerts_client_from(|_| None).0.is_none());
    assert!(alerts_client_from(|_| Some(String::new())).0.is_none());
}

#[test]
fn alerts_client_present_with_a_token() {
    let lookup = |key: &str| (key == "GITHUB_ALERTS_TOKEN").then(|| "t".to_string());
    assert!(alerts_client_from(lookup).0.is_some());
}

#[test]
fn a_skift_address_puts_skift_on_the_tasks_side() {
    let choice = with(&[
        ("DATABASE_URL", "postgres://db"),
        ("SKIFT_ADDRESS", "https://skift.example.test"),
    ])
    .unwrap();
    assert!(matches!(
        choice,
        Choice::Route { tasks: TasksSide::Skift { address }, .. } if address == "https://skift.example.test"
    ));
}

#[test]
fn skift_and_taskchampion_together_are_an_error() {
    let mut env = taskchampion();
    env.push(("DATABASE_URL", "postgres://db"));
    env.push(("SKIFT_ADDRESS", "https://skift.example.test"));
    assert_eq!(
        with(&env).unwrap_err(),
        "SKIFT_ADDRESS and TASKCHAMPION_SYNC_URL are both set"
    );
}

#[test]
fn skift_without_a_database_means_store_required() {
    assert!(matches!(
        with(&[("SKIFT_ADDRESS", "https://skift.example.test")]).unwrap(),
        Choice::StoreRequired
    ));
}

#[test]
fn an_empty_skift_address_is_not_set() {
    let choice = with(&[("DATABASE_URL", "postgres://db"), ("SKIFT_ADDRESS", "")]).unwrap();
    assert!(matches!(
        choice,
        Choice::Route {
            tasks: TasksSide::Log,
            ..
        }
    ));
}

#[test]
fn a_skift_address_without_a_scheme_or_absolute_path_is_an_error() {
    for bad in [
        "skift.example.test",
        "skift.example.test:8080",
        "run/skift.sock",
    ] {
        let err = with(&[("DATABASE_URL", "postgres://db"), ("SKIFT_ADDRESS", bad)]).unwrap_err();
        assert_eq!(
            err, "SKIFT_ADDRESS is not an http(s) URL or an absolute socket path",
            "{bad}"
        );
    }
    for good in [
        "http://skift.example.test",
        "https://skift.example.test",
        "/run/skift.sock",
    ] {
        assert!(
            with(&[("DATABASE_URL", "postgres://db"), ("SKIFT_ADDRESS", good)]).is_ok(),
            "{good}"
        );
    }
}

fn reader(pairs: &[(&'static str, &'static str)]) -> Result<BugsinkReader, String> {
    let map: HashMap<&str, &str> = pairs.iter().copied().collect();
    bugsink_reader_from(|k| map.get(k).map(|v| v.to_string()), true)
}

const BUGSINK: [(&str, &str); 2] = [
    ("BUGSINK_DSN", "http://0123abcd@bugsink.example/7"),
    ("BUGSINK_API_TOKEN", "t"),
];

#[test]
fn bugsink_issues_files_to_github_unless_told_otherwise() {
    let mut env = BUGSINK.to_vec();
    env.push(("SKIFT_ADDRESS", "http://skift.example.test"));
    for setting in [None, Some(""), Some("github")] {
        let mut env = env.clone();
        if let Some(value) = setting {
            env.push(("BUGSINK_ISSUES_DESTINATION", value));
        }
        let reading = reader(&env).unwrap().0.unwrap();
        assert_eq!(reading.destination, Destination::Github);
        assert!(reading.skift.is_none(), "the default reads no skift");
    }
}

#[test]
fn the_skift_destination_reads_nodes() {
    let mut env = BUGSINK.to_vec();
    env.push(("SKIFT_ADDRESS", "http://skift.example.test"));
    env.push(("BUGSINK_ISSUES_DESTINATION", "skift"));
    let reading = reader(&env).unwrap().0.unwrap();
    assert_eq!(reading.destination, Destination::Skift);
    assert!(reading.skift.is_some());
}

#[test]
fn the_skift_destination_without_an_address_fails_even_with_no_bugsink() {
    for env in [
        vec![("BUGSINK_ISSUES_DESTINATION", "skift")],
        vec![
            ("BUGSINK_ISSUES_DESTINATION", "skift"),
            ("SKIFT_ADDRESS", ""),
        ],
        [&BUGSINK[..], &[("BUGSINK_ISSUES_DESTINATION", "skift")]].concat(),
    ] {
        assert_eq!(
            reader(&env).err().unwrap(),
            "BUGSINK_ISSUES_DESTINATION is skift but SKIFT_ADDRESS is not set"
        );
    }
}

#[test]
fn an_unknown_destination_is_an_error() {
    for bad in ["Skift", "taskwarrior", "both"] {
        let err = reader(&[("BUGSINK_ISSUES_DESTINATION", bad)])
            .err()
            .unwrap();
        assert_eq!(err, "BUGSINK_ISSUES_DESTINATION is not github or skift");
    }
}

fn line(pairs: &[(&'static str, &'static str)], live: bool) -> String {
    startup_line(&with(pairs).unwrap(), live)
}

#[test]
fn the_startup_line_names_the_mode_and_both_sides() {
    let pairs = [
        ("DATABASE_URL", "postgres://x"),
        ("GITHUB_TOKEN", "ghp_invented"),
        ("SKIFT_ADDRESS", "https://skift.example.test:8443"),
    ];
    assert_eq!(
        line(&pairs, true),
        "mode=live issues=github tasks=skift(https://skift.example.test:8443)"
    );
    assert!(line(&pairs, false).starts_with("mode=dry-run "));
    assert_eq!(line(&[], false), "mode=dry-run issues=log tasks=log");
    let mut tc = taskchampion();
    tc.push(("DATABASE_URL", "postgres://x"));
    assert_eq!(line(&tc, true), "mode=live issues=log tasks=taskwarrior");
}

#[test]
fn the_startup_line_reports_the_effective_result_when_the_store_is_required() {
    let said = line(&[("GITHUB_TOKEN", "ghp_invented")], true);
    assert!(said.starts_with("mode=live "), "{said}");
    assert!(said.contains("DATABASE_URL"), "{said}");
    assert!(!said.contains("issues=github"), "{said}");
}

#[test]
fn the_startup_line_never_carries_a_secret_or_a_credential() {
    let said = line(
        &[
            ("DATABASE_URL", "postgres://dbuser:dbpass@db.example.test/x"),
            ("GITHUB_TOKEN", "ghp_invented"),
            (
                "SKIFT_ADDRESS",
                "https://user:hunter2@skift.example.test/api?token=abc#f",
            ),
        ],
        true,
    );
    assert_eq!(
        said,
        "mode=live issues=github tasks=skift(https://skift.example.test)"
    );
    let said = line(&tc_with_secret(), true);
    assert!(
        !said.contains("s3cret") && !said.contains(CLIENT_ID),
        "{said}"
    );
    assert!(!said.contains("sync.example"), "{said}");
    let socket = line(
        &[
            ("DATABASE_URL", "postgres://x"),
            ("SKIFT_ADDRESS", "/run/skift/skift.sock"),
        ],
        true,
    );
    assert_eq!(socket, "mode=live issues=log tasks=skift(unix socket)");
}

fn tc_with_secret() -> Vec<(&'static str, &'static str)> {
    let mut tc = taskchampion();
    tc.push(("DATABASE_URL", "postgres://x"));
    tc
}

#[test]
fn only_a_skift_tasks_side_gives_the_alert_scan_open_nodes() {
    let open = |pairs: &[(&'static str, &'static str)]| {
        open_nodes_from(&with(pairs).unwrap()).unwrap().0.is_some()
    };
    let db = ("DATABASE_URL", "postgres://db");
    assert!(open(&[db, ("SKIFT_ADDRESS", "https://skift.example.test")]));
    assert!(!open(&[db]));
    assert!(!open(&[("SKIFT_ADDRESS", "https://skift.example.test")]));
    let mut taskwarrior = taskchampion();
    taskwarrior.push(db);
    assert!(!open(&taskwarrior));
}
