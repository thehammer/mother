package main

import (
	"encoding/json"
	"os"
	"sync"
	"time"
)

// statusLineCache reads $MOTHER_ROOT/runner/status-lines.json (written by mother-runner's
// _maybe_write_status_lines: {updated_at, jobs: {<id>: <status object>}}) and serves one job's
// derived status. It is a pure read, like attentionReasons: a missing or unparseable file adds
// nothing, and the file is re-read only when its mtime or size changes.
type statusLineCache struct {
	path string

	mu    sync.Mutex
	mtime time.Time
	size  int64
	seen  bool
	jobs  map[string]json.RawMessage
}

func newStatusLineCache(path string) *statusLineCache {
	return &statusLineCache{path: path}
}

// reload refreshes the cached map when the file changed. Callers hold c.mu.
func (c *statusLineCache) reload() {
	fi, err := os.Stat(c.path)
	if err != nil {
		c.jobs, c.seen = nil, false
		return
	}
	if c.seen && fi.ModTime().Equal(c.mtime) && fi.Size() == c.size {
		return
	}
	c.mtime, c.size, c.seen = fi.ModTime(), fi.Size(), true
	c.jobs = nil
	b, err := os.ReadFile(c.path)
	if err != nil {
		return
	}
	var doc struct {
		Jobs map[string]json.RawMessage `json:"jobs"`
	}
	if json.Unmarshal(b, &doc) != nil {
		return
	}
	c.jobs = doc.Jobs
}

// get returns the status object for a job, if the file has one.
func (c *statusLineCache) get(id string) (json.RawMessage, bool) {
	if c == nil || c.path == "" || id == "" {
		return nil, false
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	c.reload()
	raw, ok := c.jobs[id]
	if !ok || len(raw) == 0 {
		return nil, false
	}
	var probe map[string]json.RawMessage
	if json.Unmarshal(raw, &probe) != nil {
		return nil, false
	}
	return raw, true
}

// addStatus sets `status_facts` (the object) and `status_line` (its text) on m for a job; adds
// nothing when the cache has no usable entry.
func (c *statusLineCache) addStatus(m map[string]json.RawMessage, id string) {
	raw, ok := c.get(id)
	if !ok {
		return
	}
	var f struct {
		Text  *string `json:"text"`
		State *string `json:"state"`
	}
	// The file is refreshed every few seconds; a record whose state has moved on since the line was
	// derived (running -> succeeded, say) must not show the old line. A line without a `state` (an
	// older runner wrote it) is kept as before.
	if json.Unmarshal(raw, &f) == nil && f.State != nil {
		var cur string
		if b, ok := m["state"]; ok && json.Unmarshal(b, &cur) == nil && cur != *f.State {
			return
		}
	}
	m["status_facts"] = raw
	if json.Unmarshal(raw, &f) == nil && f.Text != nil {
		if b, err := json.Marshal(*f.Text); err == nil {
			m["status_line"] = b
		}
	}
}

// withStatus adds status_line / status_facts to a job record's JSON; the record is returned
// untouched when there is nothing to add or it cannot be decoded.
func (c *statusLineCache) withStatus(raw json.RawMessage) json.RawMessage {
	if c == nil {
		return raw
	}
	m := map[string]json.RawMessage{}
	if json.Unmarshal(raw, &m) != nil {
		return raw
	}
	var id string
	if b, ok := m["id"]; ok {
		_ = json.Unmarshal(b, &id)
	}
	before := len(m)
	c.addStatus(m, id)
	if len(m) == before {
		return raw
	}
	out, err := json.Marshal(m)
	if err != nil {
		return raw
	}
	return out
}
