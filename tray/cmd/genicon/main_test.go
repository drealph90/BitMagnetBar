package main

import (
	"bytes"
	"encoding/binary"
	"testing"

	"github.com/drealph90/BitMagnetBar/internal/appicon"
	"github.com/tc-hib/winres"
)

func TestBuildResourceSetAndCOFF(t *testing.T) {
	rs, err := buildResourceSet(appicon.RenderAppIconICO(), "v1.1.0")
	if err != nil {
		t.Fatalf("buildResourceSet failed: %v", err)
	}
	if rs.Count() == 0 {
		t.Fatalf("expected non-empty ResourceSet")
	}

	cases := []struct {
		arch        winres.Arch
		wantMachine uint16
	}{
		{winres.ArchAMD64, 0x8664},
		{winres.ArchARM64, 0xAA64},
	}
	for _, tc := range cases {
		var buf bytes.Buffer
		if err := rs.WriteObject(&buf, tc.arch); err != nil {
			t.Fatalf("WriteObject(%s) failed: %v", tc.arch, err)
		}
		b := buf.Bytes()
		if len(b) < 20 {
			t.Fatalf("COFF object too short for %s: %d", tc.arch, len(b))
		}
		if got := binary.LittleEndian.Uint16(b[:2]); got != tc.wantMachine {
			t.Fatalf("COFF machine mismatch for %s: got 0x%x, want 0x%x", tc.arch, got, tc.wantMachine)
		}
	}
}

func TestParseVersionQuad(t *testing.T) {
	quad, str := parseVersionQuad("v1.1.0-beta.1")
	wantQuad := [4]uint16{1, 1, 0, 0}
	if quad != wantQuad || str != "1.1.0.0" {
		t.Fatalf("parseVersionQuad got (%v, %q), want (%v, %q)", quad, str, wantQuad, "1.1.0.0")
	}
}
