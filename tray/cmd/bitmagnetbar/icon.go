package main

import "github.com/drealph90/BitMagnetBar/internal/appicon"

// RenderAppIconPNG generates the full square-squircle BitMagnetBar application icon as PNG bytes.
func RenderAppIconPNG(size int) []byte {
	return appicon.RenderAppIconPNG(size)
}

// RenderAppIconICO generates a multi-resolution Windows .ico (16, 32, 48, 256) with PNG frames.
func RenderAppIconICO() []byte {
	return appicon.RenderAppIconICO()
}

// RenderTrayIconPNG generates a 24x24 status tray icon for the given state and theme.
func RenderTrayIconPNG(kind ServiceKind, darkBackground bool, universalOutline bool) []byte {
	var state int
	switch kind {
	case KindStarting:
		state = appicon.TrayStateStarting
	case KindRunning:
		state = appicon.TrayStateRunning
	case KindStopping:
		state = appicon.TrayStateStopping
	case KindError:
		state = appicon.TrayStateError
	default:
		state = appicon.TrayStateStopped
	}
	return appicon.RenderTrayIconPNG(state, darkBackground, universalOutline)
}
