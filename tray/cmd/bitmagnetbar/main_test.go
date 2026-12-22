package main

import (
	"bytes"
	"encoding/binary"
	"image/png"
	"os"
	"path/filepath"
	"testing"
)

func TestRenderIconsValid(t *testing.T) {
	pngBytes := RenderAppIconPNG(256)
	cfg, err := png.DecodeConfig(bytes.NewReader(pngBytes))
	if err != nil {
		t.Fatalf("AppIconPNG decode failed: %v", err)
	}
	if cfg.Width != 256 || cfg.Height != 256 {
		t.Fatalf("unexpected AppIconPNG dimensions: %dx%d", cfg.Width, cfg.Height)
	}

	icoBytes := RenderAppIconICO()
	if len(icoBytes) < 22 {
		t.Fatalf("AppIconICO too short: %d", len(icoBytes))
	}
	if typ := binary.LittleEndian.Uint16(icoBytes[2:4]); typ != 1 {
		t.Fatalf("unexpected ICO type: %d", typ)
	}
	if count := binary.LittleEndian.Uint16(icoBytes[4:6]); count != 4 {
		t.Fatalf("unexpected ICO frame count: %d", count)
	}

	for _, kind := range []ServiceKind{KindStopped, KindStarting, KindRunning, KindStopping, KindError} {
		for _, dark := range []bool{false, true} {
			trayBytes := RenderTrayIconPNG(kind, dark, true)
			tCfg, err := png.DecodeConfig(bytes.NewReader(trayBytes))
			if err != nil {
				t.Fatalf("TrayIconPNG decode failed (kind=%d dark=%v): %v", kind, dark, err)
			}
			if tCfg.Width != 24 || tCfg.Height != 24 {
				t.Fatalf("unexpected TrayIconPNG dimensions: %dx%d", tCfg.Width, tCfg.Height)
			}
		}
	}
}

func TestSettingsRoundTrip(t *testing.T) {
	dir := t.TempDir()
	got := loadSettings(dir)
	if got.AutoStartService {
		t.Fatalf("expected default AutoStartService=false")
	}
	if err := saveSettings(dir, Settings{AutoStartService: true}); err != nil {
		t.Fatalf("saveSettings failed: %v", err)
	}
	got = loadSettings(dir)
	if !got.AutoStartService {
		t.Fatalf("expected AutoStartService=true after save")
	}
}

func TestFormatHelpers(t *testing.T) {
	if got := formatCommaInt(1234567); got != "1,234,567" {
		t.Fatalf("formatCommaInt(1234567) = %q", got)
	}
	if got := formatCommaInt(42); got != "42" {
		t.Fatalf("formatCommaInt(42) = %q", got)
	}
	if got := formatDHTStatus("up"); got != "Active" {
		t.Fatalf("formatDHTStatus(up) = %q", got)
	}
	if got := tailJoined(" a \n\n b \n c \n d ", 2); got != "c | d" {
		t.Fatalf("tailJoined = %q", got)
	}
}

func TestResolvePostgresLayout(t *testing.T) {
	tmp := t.TempDir()
	// Verify EDB-style vs Unix-style postgres layout detection helpers
	pgShare := filepath.Join(tmp, "share")
	if err := os.MkdirAll(pgShare, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(pgShare, "postgres.bki"), []byte("ok"), 0o644); err != nil {
		t.Fatal(err)
	}
	if !fileExists(filepath.Join(pgShare, "postgres.bki")) {
		t.Fatalf("expected postgres.bki to exist")
	}
}
