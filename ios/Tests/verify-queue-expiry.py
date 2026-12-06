#!/usr/bin/env python3
"""Check the Swift queue expiry fixture oracle against the watcher, offline."""
import os
from pathlib import Path
import re
import subprocess
import tempfile


def go_function(path, name):
    # Top-level Go closing braces are unindented in gofmt output. Extract the
    # actual function, not a second copy of its layouts or comparison logic.
    match = re.search(rf'^func {name}\([^\n]*\n.*?^\}}', path.read_text(), re.M | re.S)
    if match is None:
        raise RuntimeError(f'{name} not found in {path}')
    return match[0]


fixtures = Path(__file__).resolve().parent
root = fixtures.parents[1]
internal = root / 'server/internal'
diff = internal / 'orderwatch/diff.go'
types = internal / 'types/types.go'
layout = re.search(r'^const NowISOLayout = .+$', types.read_text(), re.M)
if layout is None:
    raise RuntimeError(f'NowISOLayout not found in {types}')
# In the extracted parser only, replace the package qualifier with a local
# reference to the extracted types.ParseTS so no server or SDK code is run.
source = '\n'.join([
    'package main\nimport ("encoding/json"; "fmt"; "os"; "strings"; "time")',
    layout.group(0),
    go_function(types, 'ParseTS'),
    go_function(diff, 'parseOVHTime').replace('types.ParseTS', 'ParseTS'),
    go_function(diff, 'effectiveStatus'),
    '''
func main() {
    var cases []struct {
        Expiry string
        UnixSeconds *int64
        Nanosecond *int
        ClientRejects bool
    }
    if err := json.NewDecoder(os.Stdin).Decode(&cases); err != nil {
        panic(err)
    }
    if _, offset := time.Unix(1796724000, 0).In(time.Local).Zone(); offset != -8 * 3600 {
        panic("expected non-UTC local timezone")
    }
    for _, c := range cases {
        deadline, ok := parseOVHTime(c.Expiry)
        if (c.ClientRejects && !ok) || ok != (c.UnixSeconds != nil) || ok != (c.Nanosecond != nil) ||
            (ok && (deadline.Unix() != *c.UnixSeconds || deadline.Nanosecond() != *c.Nanosecond)) {
            panic(fmt.Sprintf("unexpected watcher parse for %q: %v, %v", c.Expiry, deadline, ok))
        }
        if ok && (effectiveStatus("notPaid", c.Expiry, deadline.Add(-time.Millisecond)) != "notPaid" ||
            effectiveStatus("notPaid", c.Expiry, deadline) != "expired" ||
            effectiveStatus("notPaid", c.Expiry, deadline.Add(time.Millisecond)) != "expired") {
            panic(fmt.Sprintf("unexpected watcher expiry boundary for %q", c.Expiry))
        }
    }
    fmt.Printf("Go watcher expiry oracle passed: %d cases\\n", len(cases))
}
''',
])
with tempfile.TemporaryDirectory(dir=root) as scratch, (fixtures / 'queue-expiry.json').open('rb') as cases:
    probe = Path(scratch) / 'main.go'
    probe.write_text(source)
    subprocess.run(['go', 'run', str(probe)], cwd=scratch, check=True, stdin=cases, env={
        **os.environ, 'TZ': 'America/Los_Angeles', 'GO111MODULE': 'off', 'GOTOOLCHAIN': 'local',
        'GOPROXY': 'off', 'GOSUMDB': 'off', 'GOVCS': '*:off', 'GOFLAGS': '',
        'GOTMPDIR': scratch,
    })
