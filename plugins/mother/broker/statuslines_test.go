package main

// statuslines_test.go — the broker serves the derived one-line job status (`status_line`) and its facts
// (`status_facts`) from $MOTHER_ROOT/runner/status-lines.json, which mother-runner writes. The broker
// never derives it itself: a missing or corrupt file, or a job the file does not know, adds nothing.
// Contract: query.list, query.get and the subscribe snapshot carry the same two keys.

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
	"time"
)

const slText = "running: gates of the previous run (supervisor pid 4242), gate swift-ci (1/1), 12 min; the resumed run starts when it exits"

func slDoc(text string) string {
	b, _ := json.Marshal(map[string]any{
		"updated_at": "2026-11-28T22:00:00Z",
		"jobs": map[string]any{
			"j-gating": map[string]any{
				"phase": "running", "reason": "gates_running", "text": text,
				"since": nil, "supervisor_pid": 4242, "gate": nil, "outlived_s": nil,
			},
		},
	})
	return string(b)
}

// statusFixture builds a hub with two ready jobs (j-gating is in the status file, j-other is not) and
// points the runner at <tmp>/runner/status-lines.json. The file is NOT created.
func statusFixture(t *testing.T) (*testHub, string) {
	t.Helper()
	th := newTestHub(t, 1024)
	path := filepath.Join(th.tmpRoot, "runner", "status-lines.json")
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	th.runner.status = newStatusLineCache(path)
	th.injectJob(t, "j-gating", map[string]any{"state": "ready"})
	th.injectJob(t, "j-other", map[string]any{"state": "ready"})
	return th, path
}

func writeStatusFile(t *testing.T, path, body string) {
	t.Helper()
	if err := os.WriteFile(path, []byte(body), 0o644); err != nil {
		t.Fatal(err)
	}
}

// slViews returns the job records as seen through query.list, query.get and the snapshot.
func slViews(t *testing.T, th *testHub) map[string]map[string]map[string]any {
	t.Helper()
	conn := th.connect(t)
	_, _ = readNext(t, conn) // hello
	out := map[string]map[string]map[string]any{"list": {}, "get": {}, "snapshot": {}}

	sendCmd(t, conn, CmdQueryList, "ql", map[string]any{})
	resp, err := readNext(t, conn)
	if err != nil {
		t.Fatal(err)
	}
	for _, j := range mustDecodeData(t, resp)["jobs"].([]any) {
		m := j.(map[string]any)
		out["list"][m["id"].(string)] = m
	}
	for _, id := range []string{"j-gating", "j-other"} {
		sendCmd(t, conn, CmdQueryGet, "qg-"+id, map[string]any{"job": id})
		r, err := readNext(t, conn)
		if err != nil {
			t.Fatal(err)
		}
		out["get"][id] = mustDecodeData(t, r)["job"].(map[string]any)
	}
	snap := subscribeSimple(t, conn, "s", nil, []string{CatState})
	for _, j := range mustDecodeData(t, snap)["jobs"].([]any) {
		m := j.(map[string]any)
		out["snapshot"][m["id"].(string)] = m
	}
	return out
}

func requireNoStatus(t *testing.T, where string, rec map[string]any) {
	t.Helper()
	if _, has := rec["status_line"]; has {
		t.Errorf("%s: status_line present, want absent: %v", where, rec["status_line"])
	}
	if _, has := rec["status_facts"]; has {
		t.Errorf("%s: status_facts present, want absent: %v", where, rec["status_facts"])
	}
}

func TestStatusLine_listGetAndSnapshotCarryLineAndFacts(t *testing.T) {
	th, path := statusFixture(t)
	writeStatusFile(t, path, slDoc(slText))

	for where, byID := range slViews(t, th) {
		rec, ok := byID["j-gating"]
		if !ok {
			t.Fatalf("%s: j-gating missing", where)
		}
		if got := rec["status_line"]; got != slText {
			t.Errorf("%s: status_line = %v, want %q", where, got, slText)
		}
		facts, ok := rec["status_facts"].(map[string]any)
		if !ok {
			t.Fatalf("%s: status_facts is %T, want object: %v", where, rec["status_facts"], rec["status_facts"])
		}
		if facts["reason"] != "gates_running" || facts["phase"] != "running" || facts["text"] != slText {
			t.Errorf("%s: status_facts = %v", where, facts)
		}
		if facts["supervisor_pid"] != float64(4242) {
			t.Errorf("%s: status_facts.supervisor_pid = %v, want 4242", where, facts["supervisor_pid"])
		}
		// The overlay adds to the job record; the job's own fields survive.
		if rec["id"] != "j-gating" || rec["state"] != "ready" {
			t.Errorf("%s: job fields disturbed: id=%v state=%v", where, rec["id"], rec["state"])
		}
	}
}

func TestStatusLine_jobNotInFileGetsNothing(t *testing.T) {
	th, path := statusFixture(t)
	writeStatusFile(t, path, slDoc(slText))

	for where, byID := range slViews(t, th) {
		rec, ok := byID["j-other"]
		if !ok {
			t.Fatalf("%s: j-other missing", where)
		}
		requireNoStatus(t, where+" j-other", rec)
	}
}

func TestStatusLine_missingFileLeavesRecordsUnchanged(t *testing.T) {
	th, _ := statusFixture(t) // file never written
	for where, byID := range slViews(t, th) {
		for id, rec := range byID {
			requireNoStatus(t, where+" "+id, rec)
		}
	}
}

func TestStatusLine_corruptFileAddsNothing(t *testing.T) {
	for name, body := range map[string]string{
		"garbage":          "{not json",
		"empty":            "",
		"jobs wrong type":  `{"updated_at":"x","jobs":["j-gating"]}`,
		"entry not object": `{"jobs":{"j-gating":"running: x"}}`,
	} {
		t.Run(name, func(t *testing.T) {
			th, path := statusFixture(t)
			writeStatusFile(t, path, body)
			for where, byID := range slViews(t, th) {
				for id, rec := range byID {
					requireNoStatus(t, where+" "+id, rec)
				}
			}
		})
	}
}

func TestStatusLine_cacheRefreshesWhenFileChanges(t *testing.T) {
	th, path := statusFixture(t)
	c := th.runner.status

	read := func() (string, bool) {
		raw, ok := c.get("j-gating")
		if !ok {
			return "", false
		}
		var f struct {
			Text string `json:"text"`
		}
		if err := json.Unmarshal(raw, &f); err != nil {
			t.Fatal(err)
		}
		return f.Text, true
	}

	// Absent, then present.
	if _, ok := read(); ok {
		t.Fatal("status served from a file that does not exist")
	}
	writeStatusFile(t, path, slDoc("running: first"))
	if got, ok := read(); !ok || got != "running: first" {
		t.Fatalf("after first write: got (%q, %v)", got, ok)
	}

	// Different size: picked up.
	writeStatusFile(t, path, slDoc("running: a considerably longer second line"))
	if got, ok := read(); !ok || got != "running: a considerably longer second line" {
		t.Fatalf("after size change: got (%q, %v)", got, ok)
	}

	// Same size, later mtime (an atomic rewrite by the runner): picked up.
	writeStatusFile(t, path, slDoc("running: a considerably longer SECOND line"))
	future := time.Now().Add(10 * time.Second)
	if err := os.Chtimes(path, future, future); err != nil {
		t.Fatal(err)
	}
	if got, ok := read(); !ok || got != "running: a considerably longer SECOND line" {
		t.Fatalf("after same-size mtime change: got (%q, %v)", got, ok)
	}

	// Corrupted: nothing served (not the stale previous value).
	writeStatusFile(t, path, "{broken")
	if _, ok := read(); ok {
		t.Fatal("stale status served after the file turned corrupt")
	}

	// Removed: nothing served.
	writeStatusFile(t, path, slDoc("running: back again"))
	if got, ok := read(); !ok || got != "running: back again" {
		t.Fatalf("after recovery: got (%q, %v)", got, ok)
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if _, ok := read(); ok {
		t.Fatal("stale status served after the file was removed")
	}
}

func TestStatusLine_queryGetSeesUpdatedFileWithoutRestart(t *testing.T) {
	th, path := statusFixture(t)
	writeStatusFile(t, path, slDoc("running: before"))
	conn := th.connect(t)
	_, _ = readNext(t, conn)

	get := func(id string) map[string]any {
		sendCmd(t, conn, CmdQueryGet, "g-"+id, map[string]any{"job": id})
		r, err := readNext(t, conn)
		if err != nil {
			t.Fatal(err)
		}
		return mustDecodeData(t, r)["job"].(map[string]any)
	}
	if got := get("j-gating")["status_line"]; got != "running: before" {
		t.Fatalf("first read: %v", got)
	}
	writeStatusFile(t, path, slDoc("held: something else entirely"))
	if got := get("j-gating")["status_line"]; got != "held: something else entirely" {
		t.Fatalf("after update: %v", got)
	}
}

// A line derived while the job was `running` must not be shown once the job's record says `succeeded`
// (the file is only refreshed every few seconds); a line for the state the record is in is shown.
func TestStatusLine_lineDerivedForAnotherStateIsDropped(t *testing.T) {
	th, path := statusFixture(t) // j-gating is `ready`
	doc := func(state string) string {
		b, _ := json.Marshal(map[string]any{
			"updated_at": "2026-11-28T22:00:00Z",
			"jobs": map[string]any{"j-gating": map[string]any{
				"phase": "running", "reason": "worker", "text": "running: starting", "state": state,
				"since": nil, "supervisor_pid": nil, "gate": nil, "outlived_s": nil,
			}},
		})
		return string(b)
	}
	writeStatusFile(t, path, doc("running"))
	for where, byID := range slViews(t, th) {
		requireNoStatus(t, where+" stale line", byID["j-gating"])
	}
	writeStatusFile(t, path, doc("ready"))
	time.Sleep(10 * time.Millisecond)
	for where, byID := range slViews(t, th) {
		if byID["j-gating"]["status_line"] != "running: starting" {
			t.Errorf("%s: matching-state line dropped: %v", where, byID["j-gating"])
		}
	}
}
