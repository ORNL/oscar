package imager

import (
	"errors"
	"fmt"
	"strings"
)

// Pure-Go ISO/IEC 18004 QR Code Generator (Versions 1..6, ECC Level L, Byte mode),
// matching oscar-installer-lib.py:generate_qr_matrix / render_qr_lines.

var (
	qrGFExp [512]int
	qrGFLog [256]int
)

type qrVersionSpec struct {
	size   int
	dataCW int
	ecCW   int
	align  []int
}

var qrSpecs = map[int]qrVersionSpec{
	1: {size: 21, dataCW: 19, ecCW: 7, align: nil},
	2: {size: 25, dataCW: 34, ecCW: 10, align: []int{6, 18}},
	3: {size: 29, dataCW: 55, ecCW: 15, align: []int{6, 22}},
	4: {size: 33, dataCW: 80, ecCW: 20, align: []int{6, 26}},
	5: {size: 37, dataCW: 108, ecCW: 26, align: []int{6, 30}},
	6: {size: 41, dataCW: 136, ecCW: 18, align: []int{6, 34}},
}

func init() {
	x := 1
	for i := range 255 {
		qrGFExp[i] = x
		qrGFLog[x] = i
		x <<= 1
		if x&0x100 != 0 {
			x ^= 0x11d
		}
	}
	for i := 255; i < 512; i++ {
		qrGFExp[i] = qrGFExp[i-255]
	}
}

func qrGFMul(a, b int) int {
	if a == 0 || b == 0 {
		return 0
	}
	return qrGFExp[qrGFLog[a]+qrGFLog[b]]
}

func qrReedSolomon(data []int, ecCount int) []int {
	gen := []int{1}
	for i := range ecCount {
		nxt := make([]int, len(gen)+1)
		factor := qrGFExp[i]
		for j, coeff := range gen {
			nxt[j] ^= coeff
			nxt[j+1] ^= qrGFMul(coeff, factor)
		}
		gen = nxt
	}
	rem := make([]int, len(data)+ecCount)
	copy(rem, data)
	for i := range len(data) {
		lead := rem[i]
		if lead != 0 {
			for j := 1; j < len(gen); j++ {
				rem[i+j] ^= qrGFMul(gen[j], lead)
			}
		}
	}
	return rem[len(data):]
}

func qrFormatBits(mask int) int {
	data := (0b01 << 3) | mask // ECC Level L = 01
	rem := data << 10
	for i := 4; i >= 0; i-- {
		if rem&(1<<(i+10)) != 0 {
			rem ^= 0x537 << i
		}
	}
	return ((data << 10) | rem) ^ 0x5412
}

// GenerateQRMatrix generates an ISO/IEC 18004 boolean matrix (true = dark module) for text (<= 134 UTF-8 bytes).
func GenerateQRMatrix(text string) ([][]bool, error) {
	raw := []byte(text)
	chosenVer := 0
	for ver := 1; ver <= 6; ver++ {
		if len(raw)+2 <= qrSpecs[ver].dataCW {
			chosenVer = ver
			break
		}
	}
	if chosenVer == 0 {
		return nil, errors.New("QR text too long (max 134 bytes)")
	}

	spec := qrSpecs[chosenVer]
	size := spec.size
	var bits []int
	pushBits := func(val, width int) {
		for shift := width - 1; shift >= 0; shift-- {
			bits = append(bits, (val>>shift)&1)
		}
	}
	pushBits(0b0100, 4) // Byte mode
	pushBits(len(raw), 8)
	for _, b := range raw {
		pushBits(int(b), 8)
	}
	term := min(4, spec.dataCW*8-len(bits))
	pushBits(0, term)
	for len(bits)%8 != 0 {
		bits = append(bits, 0)
	}
	codewords := make([]int, 0, spec.dataCW)
	for i := 0; i < len(bits); i += 8 {
		val := 0
		for _, b := range bits[i : i+8] {
			val = (val << 1) | b
		}
		codewords = append(codewords, val)
	}
	padBytes := [2]int{0xEC, 0x11}
	for idx := 0; len(codewords) < spec.dataCW; idx++ {
		codewords = append(codewords, padBytes[idx&1])
	}

	var finalCW []int
	if chosenVer == 6 {
		b1, b2 := codewords[:68], codewords[68:]
		e1, e2 := qrReedSolomon(b1, spec.ecCW), qrReedSolomon(b2, spec.ecCW)
		for i := range 68 {
			finalCW = append(finalCW, b1[i], b2[i])
		}
		for i := range spec.ecCW {
			finalCW = append(finalCW, e1[i], e2[i])
		}
	} else {
		finalCW = append(codewords, qrReedSolomon(codewords, spec.ecCW)...)
	}

	stream := make([]int, 0, len(finalCW)*8)
	for _, cw := range finalCW {
		for shift := 7; shift >= 0; shift-- {
			stream = append(stream, (cw>>shift)&1)
		}
	}

	grid := make([][]bool, size)
	isFunc := make([][]bool, size)
	for r := range size {
		grid[r] = make([]bool, size)
		isFunc[r] = make([]bool, size)
	}
	setFunc := func(r, c int, val bool) {
		grid[r][c] = val
		isFunc[r][c] = true
	}
	drawFinder := func(r0, c0 int) {
		for dr := -1; dr <= 7; dr++ {
			for dc := -1; dc <= 7; dc++ {
				r, c := r0+dr, c0+dc
				if r >= 0 && r < size && c >= 0 && c < size {
					inOuter := dr >= 0 && dr <= 6 && dc >= 0 && dc <= 6
					onBorder := dr == 0 || dr == 6 || dc == 0 || dc == 6
					inCenter := dr >= 2 && dr <= 4 && dc >= 2 && dc <= 4
					setFunc(r, c, inOuter && (onBorder || inCenter))
				}
			}
		}
	}
	drawFinder(0, 0)
	drawFinder(0, size-7)
	drawFinder(size-7, 0)

	for _, r := range spec.align {
		for _, c := range spec.align {
			if isFunc[r][c] {
				continue
			}
			for dr := -2; dr <= 2; dr++ {
				for dc := -2; dc <= 2; dc++ {
					onEdge := dr == -2 || dr == 2 || dc == -2 || dc == 2
					setFunc(r+dr, c+dc, onEdge || (dr == 0 && dc == 0))
				}
			}
		}
	}
	for i := 8; i < size-8; i++ {
		setFunc(6, i, i%2 == 0)
		setFunc(i, 6, i%2 == 0)
	}
	setFunc(size-8, 8, true) // dark module
	for i := range 9 {
		if i != 6 {
			isFunc[8][i] = true
			isFunc[i][8] = true
		}
	}
	for i := size - 8; i < size; i++ {
		isFunc[8][i] = true
		isFunc[i][8] = true
	}

	bitIdx := 0
	upward := true
	for col := size - 1; col > 0; col -= 2 {
		if col == 6 {
			col--
		}
		for step := range size {
			r := step
			if upward {
				r = size - 1 - step
			}
			for _, dc := range [2]int{0, -1} {
				c := col + dc
				if !isFunc[r][c] {
					v := false
					if bitIdx < len(stream) {
						v = stream[bitIdx] != 0
					}
					bitIdx++
					grid[r][c] = v
				}
			}
		}
		upward = !upward
	}

	out := make([][]bool, size)
	for r := range size {
		out[r] = make([]bool, size)
		for c := range size {
			val := grid[r][c]
			if !isFunc[r][c] && (r+c)%2 == 0 {
				val = !val
			}
			out[r][c] = val
		}
	}

	fmtVal := qrFormatBits(0)
	coordsA := [15][2]int{
		{8, 0}, {8, 1}, {8, 2}, {8, 3}, {8, 4}, {8, 5}, {8, 7}, {8, 8},
		{7, 8}, {5, 8}, {4, 8}, {3, 8}, {2, 8}, {1, 8}, {0, 8},
	}
	coordsB := [15][2]int{
		{size - 1, 8}, {size - 2, 8}, {size - 3, 8}, {size - 4, 8},
		{size - 5, 8}, {size - 6, 8}, {size - 7, 8},
		{8, size - 8}, {8, size - 7}, {8, size - 6}, {8, size - 5},
		{8, size - 4}, {8, size - 3}, {8, size - 2}, {8, size - 1},
	}
	for i := range 15 {
		bit := ((fmtVal >> (14 - i)) & 1) != 0
		out[coordsA[i][0]][coordsA[i][1]] = bit
		out[coordsB[i][0]][coordsB[i][1]] = bit
	}
	return out, nil
}

// RenderQRLines formats a QR code for terminal consoles (Unicode half-blocks or ASCII).
func RenderQRLines(text string, asciiOnly bool) ([]string, error) {
	mat, err := GenerateQRMatrix(text)
	if err != nil {
		return nil, err
	}
	const quiet = 2
	n := len(mat)
	h := n + 2*quiet
	padded := make([][]bool, h)
	for r := range h {
		padded[r] = make([]bool, h)
	}
	for r := range n {
		for c := range n {
			padded[r+quiet][c+quiet] = mat[r][c]
		}
	}

	if asciiOnly {
		lines := make([]string, h)
		for r := range h {
			var sb strings.Builder
			for c := range h {
				if padded[r][c] {
					sb.WriteString("##")
				} else {
					sb.WriteString("  ")
				}
			}
			lines[r] = sb.String()
		}
		return lines, nil
	}

	var lines []string
	for r := 0; r < h; r += 2 {
		top := padded[r]
		var bot []bool
		if r+1 < h {
			bot = padded[r+1]
		} else {
			bot = make([]bool, h)
		}
		var sb strings.Builder
		for c := range h {
			t, b := top[c], bot[c]
			switch {
			case !t && !b:
				sb.WriteRune('\u2588')
			case !t && b:
				sb.WriteRune('\u2580')
			case t && !b:
				sb.WriteRune('\u2584')
			default:
				sb.WriteByte(' ')
			}
		}
		lines = append(lines, sb.String())
	}
	return lines, nil
}

// RenderQRSVG returns a compact inline SVG rendering of the QR code (for Handover Guides / UI).
func RenderQRSVG(text string) (string, error) {
	mat, err := GenerateQRMatrix(text)
	if err != nil {
		return "", err
	}
	const quiet = 2
	size := len(mat) + 2*quiet
	var sb strings.Builder
	fmt.Fprintf(&sb, `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 %d %d" width="128" height="128" role="img" aria-label="QR Code"><rect width="%d" height="%d" fill="#fff"/><path fill="#111" d="`, size, size, size, size)
	for r, row := range mat {
		for c, dark := range row {
			if dark {
				fmt.Fprintf(&sb, "M%d,%dh1v1h-1z", c+quiet, r+quiet)
			}
		}
	}
	sb.WriteString(`"/></svg>`)
	return sb.String(), nil
}
