package appicon

import (
	"bytes"
	"encoding/binary"
	"image"
	"image/color"
	"image/png"
	"math"
)

const (
	TrayStateStopped = iota
	TrayStateStarting
	TrayStateRunning
	TrayStateStopping
	TrayStateError
)

// RenderAppIconPNG generates the square-squircle BitMagnetBar application icon as PNG bytes.
func RenderAppIconPNG(size int) []byte {
	img := image.NewNRGBA(image.Rect(0, 0, size, size))
	scale := float64(size) / 1024.0

	inset := 64.0 * scale
	rectMin := inset
	rectMax := float64(size) - inset
	radius := 210.0 * scale

	glowX := 512.0 * scale
	glowY := (1024.0 - 560.0) * scale
	glowRadius := 420.0 * scale

	cx := 512.0 * scale
	arcCenterY := (1024.0 - 440.0) * scale
	topY := (1024.0 - 660.0) * scale
	tipTopY := (1024.0 - 738.0) * scale
	arcR := 170.0 * scale
	halfStroke := 52.0 * scale

	dotX := 512.0 * scale
	dotY := (1024.0 - 690.0) * scale
	dotR := 40.0 * scale

	for y := 0; y < size; y++ {
		py := float64(y) + 0.5
		for x := 0; x < size; x++ {
			px := float64(x) + 0.5

			sd := sdRoundedBox(px, py, rectMin, rectMin, rectMax, rectMax, radius)
			cov := clamp01(0.5 - sd)
			if cov <= 0 {
				continue
			}

			t := clamp01(((px-rectMin)*0.5 + (rectMax-py)*0.866) / ((rectMax - rectMin) * 1.15))
			bg := mixColors3(
				color.NRGBA{20, 28, 46, 255},
				color.NRGBA{33, 54, 92, 255},
				color.NRGBA{26, 84, 122, 255},
				t,
			)

			gd := math.Hypot(px-glowX, py-glowY)
			if gd < glowRadius {
				ga := 0.30 * (1.0 - gd/glowRadius)
				bg = blendOver(bg, color.NRGBA{64, 199, 245, uint8(ga * 255)})
			}

			waveCY := (1024.0 - 630.0) * scale
			wd := math.Hypot(px-cx, py-waveCY)
			if py < waveCY {
				ang := math.Atan2(waveCY-py, px-cx) * 180.0 / math.Pi
				if ang >= 25 && ang <= 155 {
					for _, wr := range []struct {
						r     float64
						alpha float64
					}{
						{290.0 * scale, 0.18},
						{370.0 * scale, 0.12},
					} {
						d := math.Abs(wd - wr.r)
						if d < 5.0*scale+1.0 {
							wc := clamp01(1.0 - math.Max(0, d-5.0*scale))
							bg = blendOver(bg, color.NRGBA{140, 230, 255, uint8(wr.alpha * wc * 255)})
						}
					}
				}
			}

			md := sdMagnet(px, py, cx, arcCenterY, topY, arcR, halfStroke)
			mc := clamp01(0.5 - md)
			if mc > 0 {
				bg = blendOver(bg, color.NRGBA{237, 245, 255, uint8(mc * 255)})
			}

			leftTip := sdRoundedBox(px, py, 290*scale, tipTopY, 394*scale, topY, 14*scale)
			rightTip := sdRoundedBox(px, py, 630*scale, tipTopY, 734*scale, topY, 14*scale)
			tc := math.Max(clamp01(0.5-leftTip), clamp01(0.5-rightTip))
			if tc > 0 {
				tt := clamp01((topY - py) / (topY - tipTopY))
				tipCol := mixColors2(color.NRGBA{46, 148, 235, 255}, color.NRGBA{71, 204, 250, 255}, tt)
				tipCol.A = uint8(tc * 255)
				bg = blendOver(bg, tipCol)
			}

			dd := math.Hypot(px-dotX, py-dotY) - dotR
			dc := clamp01(0.5 - dd)
			if dc > 0 {
				bg = blendOver(bg, color.NRGBA{89, 235, 184, uint8(dc * 255)})
			}

			rimDist := math.Abs(sd + 2.0*scale)
			if rimDist < 2.0*scale+1.0 {
				rc := clamp01(1.0 - math.Max(0, rimDist-2.0*scale))
				bg = blendOver(bg, color.NRGBA{255, 255, 255, uint8(0.16 * rc * 255)})
			}

			bg.A = uint8(float64(bg.A) * cov)
			img.SetNRGBA(x, y, bg)
		}
	}

	var buf bytes.Buffer
	_ = png.Encode(&buf, img)
	return buf.Bytes()
}

// RenderAppIconICO generates a multi-resolution Windows .ico (16, 32, 48, 256) with PNG frames.
func RenderAppIconICO() []byte {
	sizes := []int{16, 32, 48, 256}
	frames := make([][]byte, len(sizes))
	for i, sz := range sizes {
		frames[i] = RenderAppIconPNG(sz)
	}

	var out bytes.Buffer
	_ = binary.Write(&out, binary.LittleEndian, uint16(0)) // reserved
	_ = binary.Write(&out, binary.LittleEndian, uint16(1)) // type = ICO
	_ = binary.Write(&out, binary.LittleEndian, uint16(len(sizes)))

	offset := uint32(6 + 16*len(sizes))
	for i, sz := range sizes {
		dim := uint8(sz)
		if sz >= 256 {
			dim = 0
		}
		out.WriteByte(dim)
		out.WriteByte(dim)
		out.WriteByte(0)
		out.WriteByte(0)
		_ = binary.Write(&out, binary.LittleEndian, uint16(1))
		_ = binary.Write(&out, binary.LittleEndian, uint16(32))
		_ = binary.Write(&out, binary.LittleEndian, uint32(len(frames[i])))
		_ = binary.Write(&out, binary.LittleEndian, offset)
		offset += uint32(len(frames[i]))
	}
	for _, f := range frames {
		out.Write(f)
	}
	return out.Bytes()
}

// RenderTrayIconPNG generates a 24x24 status tray icon for the given state and theme.
func RenderTrayIconPNG(state int, darkBackground bool, universalOutline bool) []byte {
	const size = 24
	img := image.NewNRGBA(image.Rect(0, 0, size, size))

	var fg color.NRGBA
	var alpha float64
	if darkBackground {
		fg = color.NRGBA{242, 246, 252, 255}
	} else {
		fg = color.NRGBA{26, 35, 50, 255}
	}
	switch state {
	case TrayStateRunning:
		alpha = 1.0
	case TrayStateStarting, TrayStateStopping, TrayStateError:
		alpha = 0.90
	default:
		alpha = 0.65
	}

	cx := 12.0
	arcCenterY := 14.2
	topY := 6.2
	tipTopY := 3.6
	arcR := 5.4
	halfStroke := 1.45

	for y := 0; y < size; y++ {
		py := float64(y) + 0.5
		for x := 0; x < size; x++ {
			px := float64(x) + 0.5
			var pxCol color.NRGBA

			md := sdMagnet(px, py, cx, arcCenterY, topY, arcR, halfStroke)
			lt := sdRoundedBox(px, py, cx-arcR-halfStroke, tipTopY, cx-arcR+halfStroke, topY, 0.4)
			rt := sdRoundedBox(px, py, cx+arcR-halfStroke, tipTopY, cx+arcR+halfStroke, topY, 0.4)
			shapeDist := math.Min(md, math.Min(lt, rt))

			if universalOutline {
				outlineCov := clamp01(0.5 - (shapeDist - 0.9))
				if outlineCov > 0 {
					pxCol = blendOver(pxCol, color.NRGBA{15, 23, 42, uint8(0.65 * alpha * outlineCov * 255)})
				}
			}

			cov := clamp01(0.5 - shapeDist)
			if cov > 0 {
				c := fg
				c.A = uint8(alpha * cov * 255)
				pxCol = blendOver(pxCol, c)
			}

			switch state {
			case TrayStateRunning:
				d := math.Hypot(px-12.0, py-6.0) - 2.2
				if c := clamp01(0.5 - d); c > 0 {
					pxCol = blendOver(pxCol, color.NRGBA{16, 185, 129, uint8(c * 255)})
				}
			case TrayStateStarting, TrayStateStopping:
				d := math.Hypot(px-19.0, py-19.0) - 2.7
				if c := clamp01(0.5 - d); c > 0 {
					pxCol = blendOver(pxCol, color.NRGBA{245, 158, 11, uint8(c * 255)})
				}
			case TrayStateError:
				d := math.Hypot(px-19.0, py-19.0) - 2.9
				if c := clamp01(0.5 - d); c > 0 {
					pxCol = blendOver(pxCol, color.NRGBA{239, 68, 68, uint8(c * 255)})
				}
			}

			if pxCol.A > 0 {
				img.SetNRGBA(x, y, pxCol)
			}
		}
	}

	var buf bytes.Buffer
	_ = png.Encode(&buf, img)
	return buf.Bytes()
}

func sdMagnet(px, py, cx, arcCY, topY, arcR, halfStroke float64) float64 {
	dLeft := sdSegment(px, py, cx-arcR, topY, cx-arcR, arcCY) - halfStroke
	dRight := sdSegment(px, py, cx+arcR, topY, cx+arcR, arcCY) - halfStroke

	dArc := 1e9
	if py >= arcCY {
		dArc = math.Abs(math.Hypot(px-cx, py-arcCY)-arcR) - halfStroke
	} else {
		dArc = math.Min(dLeft, dRight)
	}
	return math.Min(dArc, math.Min(dLeft, dRight))
}

func sdSegment(px, py, ax, ay, bx, by float64) float64 {
	pax, pay := px-ax, py-ay
	bax, bay := bx-ax, by-ay
	denom := bax*bax + bay*bay
	h := 0.0
	if denom > 0 {
		h = clamp01((pax*bax + pay*bay) / denom)
	}
	return math.Hypot(pax-bax*h, pay-bay*h)
}

func sdRoundedBox(px, py, x0, y0, x1, y1, r float64) float64 {
	cx := (x0 + x1) * 0.5
	cy := (y0 + y1) * 0.5
	hx := (x1-x0)*0.5 - r
	hy := (y1-y0)*0.5 - r
	dx := math.Abs(px-cx) - hx
	dy := math.Abs(py-cy) - hy
	outside := math.Hypot(math.Max(dx, 0), math.Max(dy, 0))
	inside := math.Min(math.Max(dx, dy), 0)
	return outside + inside - r
}

func clamp01(v float64) float64 {
	if v < 0 {
		return 0
	}
	if v > 1 {
		return 1
	}
	return v
}

func mixColors2(a, b color.NRGBA, t float64) color.NRGBA {
	u := 1.0 - t
	return color.NRGBA{
		R: uint8(float64(a.R)*u + float64(b.R)*t),
		G: uint8(float64(a.G)*u + float64(b.G)*t),
		B: uint8(float64(a.B)*u + float64(b.B)*t),
		A: uint8(float64(a.A)*u + float64(b.A)*t),
	}
}

func mixColors3(a, b, c color.NRGBA, t float64) color.NRGBA {
	if t < 0.5 {
		return mixColors2(a, b, t*2.0)
	}
	return mixColors2(b, c, (t-0.5)*2.0)
}

func blendOver(dst, src color.NRGBA) color.NRGBA {
	sa := float64(src.A) / 255.0
	da := float64(dst.A) / 255.0
	outA := sa + da*(1.0-sa)
	if outA <= 0 {
		return color.NRGBA{}
	}
	blendChan := func(sc, dc uint8) uint8 {
		v := (float64(sc)*sa + float64(dc)*da*(1.0-sa)) / outA
		if v > 255 {
			v = 255
		}
		return uint8(v + 0.5)
	}
	return color.NRGBA{
		R: blendChan(src.R, dst.R),
		G: blendChan(src.G, dst.G),
		B: blendChan(src.B, dst.B),
		A: uint8(math.Min(255, outA*255.0+0.5)),
	}
}
