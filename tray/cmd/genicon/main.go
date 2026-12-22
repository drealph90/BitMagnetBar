package main

import (
	"bytes"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/drealph90/BitMagnetBar/internal/appicon"
	"github.com/tc-hib/winres"
	"github.com/tc-hib/winres/version"
)

func main() {
	var (
		icoOut     string
		pngOut     string
		pngSize    int
		sysoDir    string
		archesFlag string
		appVersion string
	)

	flag.StringVar(&icoOut, "ico", "", "Write multi-resolution AppIcon.ico to path")
	flag.StringVar(&pngOut, "png", "", "Write square PNG application icon to path")
	flag.IntVar(&pngSize, "png-size", 256, "PNG icon size in pixels")
	flag.StringVar(&sysoDir, "syso-dir", "", "Write rsrc_windows_<arch>.syso files into directory")
	flag.StringVar(&archesFlag, "syso-arches", "amd64,arm64", "Comma-separated Windows architectures for .syso generation")
	flag.StringVar(&appVersion, "version", "1.1.0.0", "Windows file/product version (a.b.c.d)")
	flag.Parse()

	if icoOut == "" && pngOut == "" && sysoDir == "" {
		fatalf("must specify at least one of -ico, -png, or -syso-dir")
	}

	icoBytes := appicon.RenderAppIconICO()

	if icoOut != "" {
		if err := os.MkdirAll(filepath.Dir(icoOut), 0o755); err != nil {
			fatalf("create parent dir for %s: %v", icoOut, err)
		}
		if err := os.WriteFile(icoOut, icoBytes, 0o644); err != nil {
			fatalf("write %s: %v", icoOut, err)
		}
	}

	if pngOut != "" {
		if err := os.MkdirAll(filepath.Dir(pngOut), 0o755); err != nil {
			fatalf("create parent dir for %s: %v", pngOut, err)
		}
		if err := os.WriteFile(pngOut, appicon.RenderAppIconPNG(pngSize), 0o644); err != nil {
			fatalf("write %s: %v", pngOut, err)
		}
	}

	if sysoDir != "" {
		if err := os.MkdirAll(sysoDir, 0o755); err != nil {
			fatalf("create syso dir %s: %v", sysoDir, err)
		}
		rs, err := buildResourceSet(icoBytes, appVersion)
		if err != nil {
			fatalf("build Windows resource set: %v", err)
		}

		for _, rawArch := range strings.Split(archesFlag, ",") {
			archStr := strings.TrimSpace(rawArch)
			if archStr == "" {
				continue
			}
			var arch winres.Arch
			switch archStr {
			case "amd64":
				arch = winres.ArchAMD64
			case "arm64":
				arch = winres.ArchARM64
			default:
				fatalf("unsupported Windows architecture: %s", archStr)
			}

			outPath := filepath.Join(sysoDir, fmt.Sprintf("rsrc_windows_%s.syso", archStr))
			f, err := os.Create(outPath)
			if err != nil {
				fatalf("create %s: %v", outPath, err)
			}
			if err := rs.WriteObject(f, arch); err != nil {
				_ = f.Close()
				fatalf("write %s: %v", outPath, err)
			}
			if err := f.Close(); err != nil {
				fatalf("close %s: %v", outPath, err)
			}
		}
	}
}

func buildResourceSet(icoBytes []byte, appVersion string) (*winres.ResourceSet, error) {
	rs := &winres.ResourceSet{}

	icon, err := winres.LoadICO(bytes.NewReader(icoBytes))
	if err != nil {
		return nil, err
	}
	if err := rs.SetIcon(winres.ID(1), icon); err != nil {
		return nil, err
	}

	verTuple, verString := parseVersionQuad(appVersion)
	rs.SetManifest(winres.AppManifest{
		Identity: winres.AssemblyIdentity{
			Name:    "io.bitmagnet.BitMagnetBar",
			Version: verTuple,
		},
		Description:         "BitMagnetBar — Self-Contained BitMagnet DHT Crawler & PostgreSQL Tray App",
		Compatibility:       winres.Win10AndAbove,
		ExecutionLevel:      winres.AsInvoker,
		DPIAwareness:        winres.DPIPerMonitorV2,
		LongPathAware:       true,
		UseCommonControlsV6: true,
	})

	vi := version.Info{
		FileVersion:    verTuple,
		ProductVersion: verTuple,
		Type:           version.App,
	}
	_ = vi.Set(version.LangDefault, version.ProductName, "BitMagnetBar")
	_ = vi.Set(version.LangDefault, version.FileDescription, "BitMagnetBar System Tray (BitMagnet DHT Crawler + PostgreSQL 16)")
	_ = vi.Set(version.LangDefault, version.InternalName, "BitMagnetBar")
	_ = vi.Set(version.LangDefault, version.OriginalFilename, "BitMagnetBar.exe")
	_ = vi.Set(version.LangDefault, version.ProductVersion, verString)
	_ = vi.Set(version.LangDefault, version.FileVersion, verString)
	rs.SetVersionInfo(vi)

	return rs, nil
}

func parseVersionQuad(raw string) ([4]uint16, string) {
	cleaned := strings.TrimPrefix(strings.TrimSpace(raw), "v")
	if idx := strings.IndexAny(cleaned, "-+"); idx >= 0 {
		cleaned = cleaned[:idx]
	}
	parts := strings.Split(cleaned, ".")
	var quad [4]uint16
	for i := 0; i < 4 && i < len(parts); i++ {
		if v, err := strconv.ParseUint(parts[i], 10, 16); err == nil {
			quad[i] = uint16(v)
		}
	}
	return quad, fmt.Sprintf("%d.%d.%d.%d", quad[0], quad[1], quad[2], quad[3])
}

func fatalf(format string, args ...any) {
	fmt.Fprintf(os.Stderr, format+"\n", args...)
	os.Exit(1)
}
