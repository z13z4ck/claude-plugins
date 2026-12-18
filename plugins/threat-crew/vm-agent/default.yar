// threat-crew: the VM's "default" YARA ruleset (a benign test marker).
// Add rulesets as /opt/tc/yara-rules/<name>.yar (name: [a-z0-9][a-z0-9_-]*).
rule tc_test_marker
{
    meta:
        description = "threat-crew benign marker string, used by the channel tests"
    strings:
        $a = "THREATCREW-BENIGN-MARKER"
    condition:
        $a
}

rule tc_zip_magic
{
    strings:
        $pk = { 50 4B 03 04 }
    condition:
        $pk at 0
}
