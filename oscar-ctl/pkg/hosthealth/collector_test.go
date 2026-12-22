package hosthealth

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

func TestHostHealthCollectAndAtomicPublish(t *testing.T) {
	dir := t.TempDir()
	col := NewCollector(dir)
	snap, err := col.CollectAndPublish(context.Background())
	if err != nil {
		t.Fatalf("CollectAndPublish failed: %v", err)
	}
	if snap.SchemaVersion != 1 || snap.HostCPUCores == nil || *snap.HostCPUCores <= 0 {
		t.Fatalf("unexpected snapshot: %+v", snap)
	}
	if snap.DiskTotalBytes == nil || *snap.DiskTotalBytes == 0 {
		t.Fatalf("expected non-zero DiskTotalBytes")
	}

	raw, err := os.ReadFile(filepath.Join(dir, "host-health", "status.json"))
	if err != nil {
		t.Fatal(err)
	}
	var loaded Snapshot
	if err := json.Unmarshal(raw, &loaded); err != nil || loaded.SchemaVersion != 1 {
		t.Fatalf("invalid status.json: %s", string(raw))
	}
}
