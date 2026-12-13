use std::collections::HashSet;

use brined_almanac::workflows;

#[test]
fn all_registers_each_workflow_name_once() {
    let mut seen = HashSet::new();
    for workflow in workflows::all() {
        let name = workflow.name();
        assert!(seen.insert(name), "{name} is registered twice");
    }
}
