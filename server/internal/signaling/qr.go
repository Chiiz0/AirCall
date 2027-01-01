package signaling

import (
	"errors"
	"strings"
)

// qrVersionSpec defines ISO/IEC 18004 Error Correction Level L parameters for Versions 1..12.
type qrVersionSpec struct {
	version     int
	totalWords  int
	ecPerBlock  int
	g1Blocks    int
	g1DataWords int
	g2Blocks    int
	g2DataWords int
	alignCoords []int
}

var qrLevelLSpecs = []qrVersionSpec{
	{1, 26, 7, 1, 19, 0, 0, nil},
	{2, 44, 10, 1, 34, 0, 0, []int{6, 18}},
	{3, 70, 15, 1, 55, 0, 0, []int{6, 22}},
	{4, 100, 20, 1, 80, 0, 0, []int{6, 26}},
	{5, 134, 26, 1, 108, 0, 0, []int{6, 30}},
	{6, 172, 18, 2, 68, 0, 0, []int{6, 34}},
	{7, 196, 20, 2, 78, 0, 0, []int{6, 22, 38}},
	{8, 242, 24, 2, 97, 0, 0, []int{6, 24, 42}},
	{9, 292, 30, 2, 116, 0, 0, []int{6, 26, 46}},
	{10, 346, 18, 2, 68, 2, 69, []int{6, 28, 50}},
	{11, 404, 20, 4, 81, 0, 0, []int{6, 30, 54}},
	{12, 466, 24, 2, 92, 2, 93, []int{6, 32, 58}},
}

// EncodeQRMatrix encodes arbitrary UTF-8/byte data (up to 367 bytes) into an ISO/IEC 18004
// Error Correction Level L QR matrix (`true` = dark module, `false` = light module).
func EncodeQRMatrix(text string) ([][]bool, error) {
	payload := []byte(text)
	if len(payload) == 0 {
		return nil, errors.New("qr payload cannot be empty")
	}

	var spec *qrVersionSpec
	for i := range qrLevelLSpecs {
		s := &qrLevelLSpecs[i]
		dataCapBits := (s.g1Blocks*s.g1DataWords + s.g2Blocks*s.g2DataWords) * 8
		countBits := 8
		if s.version >= 10 {
			countBits = 16
		}
		if 4+countBits+len(payload)*8 <= dataCapBits {
			spec = s
			break
		}
	}
	if spec == nil {
		return nil, errors.New("qr payload exceeds version 12 capacity (367 bytes)")
	}

	dataCodewords := encodeByteModeCodewords(payload, spec)
	finalCodewords := interleaveWithReedSolomon(dataCodewords, spec)

	size := 17 + 4*spec.version
	baseGrid := make([][]bool, size)
	isFunc := make([][]bool, size)
	for r := 0; r < size; r++ {
		baseGrid[r] = make([]bool, size)
		isFunc[r] = make([]bool, size)
	}

	drawFunctionPatterns(baseGrid, isFunc, spec)
	drawCodewordsZigZag(baseGrid, isFunc, finalCodewords)

	// Evaluate all 8 ISO/IEC 18004 masks and pick the lowest penalty matrix.
	var bestGrid [][]bool
	bestPenalty := int(^uint(0) >> 1)
	for mask := 0; mask < 8; mask++ {
		cand := cloneBoolGrid(baseGrid)
		applyMask(cand, isFunc, mask)
		drawFormatBits(cand, isFunc, mask)
		if p := computeMaskPenalty(cand); p < bestPenalty {
			bestPenalty = p
			bestGrid = cand
		}
	}
	return bestGrid, nil
}

// RenderTerminalQR renders an ISO/IEC 18004 QR code using pure UTF-8 half-block characters
// (`█`, `▀`, `▄`, ` `) with zero ANSI escape noise so `docker compose logs`, `journalctl`,
// and SSH terminals display a crisp, camera-scannable QR code out of the box.
func RenderTerminalQR(text string) (string, error) {
	grid, err := EncodeQRMatrix(text)
	if err != nil {
		return "", err
	}
	n := len(grid)
	const quiet = 2
	total := n + quiet*2

	isDark := func(r, c int) bool {
		qrR := r - quiet
		qrC := c - quiet
		if qrR < 0 || qrR >= n || qrC < 0 || qrC >= n {
			return false // Quiet zone is light
		}
		return grid[qrR][qrC]
	}

	var sb strings.Builder
	for r := 0; r < total; r += 2 {
		sb.WriteString("  ")
		for c := 0; c < total; c++ {
			topDark := isDark(r, c)
			botDark := false
			if r+1 < total {
				botDark = isDark(r+1, c)
			}
			// On standard dark terminals (white text on black background), '█' is light (white) and ' ' is dark (black),
			// yielding a native black-on-white QR code with a solid white quiet zone; light terminals scan cleanly via inversion.
			switch {
			case !topDark && !botDark:
				sb.WriteRune('█')
			case topDark && botDark:
				sb.WriteRune(' ')
			case !topDark && botDark:
				sb.WriteRune('▀')
			default:
				sb.WriteRune('▄')
			}
		}
		sb.WriteByte('\n')
	}
	return sb.String(), nil
}

func encodeByteModeCodewords(payload []byte, spec *qrVersionSpec) []byte {
	totalDataBytes := spec.g1Blocks*spec.g1DataWords + spec.g2Blocks*spec.g2DataWords
	capacityBits := totalDataBytes * 8

	bits := make([]uint8, 0, capacityBits)
	appendBits := func(val int, numBits int) {
		for i := numBits - 1; i >= 0; i-- {
			bits = append(bits, uint8((val>>i)&1))
		}
	}

	// Byte mode indicator = 0100 (4)
	appendBits(0b0100, 4)
	if spec.version >= 10 {
		appendBits(len(payload), 16)
	} else {
		appendBits(len(payload), 8)
	}
	for _, b := range payload {
		appendBits(int(b), 8)
	}

	// Terminator (up to 4 zero bits)
	term := 4
	if rem := capacityBits - len(bits); rem < term {
		term = rem
	}
	appendBits(0, term)

	// Pad to byte boundary
	if mod := len(bits) % 8; mod != 0 {
		appendBits(0, 8-mod)
	}

	out := make([]byte, 0, totalDataBytes)
	for i := 0; i < len(bits); i += 8 {
		var v byte
		for j := 0; j < 8; j++ {
			v = (v << 1) | bits[i+j]
		}
		out = append(out, v)
	}

	padBytes := []byte{0xEC, 0x11}
	for i := 0; len(out) < totalDataBytes; i++ {
		out = append(out, padBytes[i%2])
	}
	return out
}

func interleaveWithReedSolomon(data []byte, spec *qrVersionSpec) []byte {
	totalBlocks := spec.g1Blocks + spec.g2Blocks
	dataBlocks := make([][]byte, 0, totalBlocks)
	ecBlocks := make([][]byte, 0, totalBlocks)
	gen := rsGeneratorPoly(spec.ecPerBlock)

	offset := 0
	for i := 0; i < spec.g1Blocks; i++ {
		blk := data[offset : offset+spec.g1DataWords]
		offset += spec.g1DataWords
		dataBlocks = append(dataBlocks, blk)
		ecBlocks = append(ecBlocks, rsComputeRemainder(blk, gen))
	}
	for i := 0; i < spec.g2Blocks; i++ {
		blk := data[offset : offset+spec.g2DataWords]
		offset += spec.g2DataWords
		dataBlocks = append(dataBlocks, blk)
		ecBlocks = append(ecBlocks, rsComputeRemainder(blk, gen))
	}

	maxDataLen := spec.g1DataWords
	if spec.g2DataWords > maxDataLen {
		maxDataLen = spec.g2DataWords
	}

	out := make([]byte, 0, spec.totalWords)
	for col := 0; col < maxDataLen; col++ {
		for b := 0; b < totalBlocks; b++ {
			if col < len(dataBlocks[b]) {
				out = append(out, dataBlocks[b][col])
			}
		}
	}
	for col := 0; col < spec.ecPerBlock; col++ {
		for b := 0; b < totalBlocks; b++ {
			out = append(out, ecBlocks[b][col])
		}
	}
	return out
}

func gfMul(x, y byte) byte {
	var z byte
	for i := 7; i >= 0; i-- {
		z = (z << 1) ^ ((z >> 7) * 0x1D)
		z ^= ((y >> i) & 1) * x
	}
	return z
}

func rsGeneratorPoly(degree int) []byte {
	res := make([]byte, degree)
	res[degree-1] = 1
	root := byte(1)
	for i := 0; i < degree; i++ {
		for j := 0; j < degree; j++ {
			res[j] = gfMul(res[j], root)
			if j+1 < degree {
				res[j] ^= res[j+1]
			}
		}
		root = gfMul(root, 0x02)
	}
	return res
}

func rsComputeRemainder(data []byte, gen []byte) []byte {
	rem := make([]byte, len(gen))
	for _, b := range data {
		factor := b ^ rem[0]
		copy(rem, rem[1:])
		rem[len(rem)-1] = 0
		for i, g := range gen {
			rem[i] ^= gfMul(g, factor)
		}
	}
	return rem
}

func drawFunctionPatterns(grid, isFunc [][]bool, spec *qrVersionSpec) {
	size := len(grid)
	setFunc := func(r, c int, dark bool) {
		grid[r][c] = dark
		isFunc[r][c] = true
	}

	// Timing lines
	for i := 0; i < size; i++ {
		setFunc(6, i, i%2 == 0)
		setFunc(i, 6, i%2 == 0)
	}

	// 3 Finder patterns + 1-module white separators
	drawFinder := func(centerR, centerC int) {
		for dy := -4; dy <= 4; dy++ {
			for dx := -4; dx <= 4; dx++ {
				r, c := centerR+dy, centerC+dx
				if r < 0 || r >= size || c < 0 || c >= size {
					continue
				}
				dist := absInt(dx)
				if absInt(dy) > dist {
					dist = absInt(dy)
				}
				setFunc(r, c, dist != 2 && dist != 4)
			}
		}
	}
	drawFinder(3, 3)
	drawFinder(3, size-4)
	drawFinder(size-4, 3)

	// Alignment patterns
	coords := spec.alignCoords
	for i := 0; i < len(coords); i++ {
		for j := 0; j < len(coords); j++ {
			if (i == 0 && j == 0) || (i == 0 && j == len(coords)-1) || (i == len(coords)-1 && j == 0) {
				continue
			}
			cr, cc := coords[i], coords[j]
			for dy := -2; dy <= 2; dy++ {
				for dx := -2; dx <= 2; dx++ {
					dist := absInt(dx)
					if absInt(dy) > dist {
						dist = absInt(dy)
					}
					setFunc(cr+dy, cc+dx, dist != 1)
				}
			}
		}
	}

	// Reserve format info bits + permanent dark module
	drawFormatBits(grid, isFunc, 0)

	// Version info blocks (Version >= 7)
	if spec.version >= 7 {
		rem := spec.version
		for i := 0; i < 12; i++ {
			rem = (rem << 1) ^ ((rem >> 11) * 0x1F25)
		}
		vBits := (spec.version << 12) | rem
		for i := 0; i < 18; i++ {
			bit := ((vBits >> i) & 1) != 0
			a := size - 11 + (i % 3)
			b := i / 3
			setFunc(b, a, bit)
			setFunc(a, b, bit)
		}
	}
}

func drawFormatBits(grid, isFunc [][]bool, mask int) {
	size := len(grid)
	// Level L = 01 (1)
	data := (0b01 << 3) | mask
	rem := data
	for i := 0; i < 10; i++ {
		rem = (rem << 1) ^ ((rem >> 9) * 0x537)
	}
	bits := ((data << 10) | rem) ^ 0x5412

	setBit := func(r, c, bitIdx int) {
		grid[r][c] = ((bits >> bitIdx) & 1) != 0
		isFunc[r][c] = true
	}

	for i := 0; i <= 5; i++ {
		setBit(i, 8, i)
	}
	setBit(7, 8, 6)
	setBit(8, 8, 7)
	setBit(8, 7, 8)
	for i := 9; i < 15; i++ {
		setBit(8, 14-i, i)
	}

	for i := 0; i < 8; i++ {
		setBit(8, size-1-i, i)
	}
	for i := 8; i < 15; i++ {
		setBit(size-15+i, 8, i)
	}
	grid[size-8][8] = true
	isFunc[size-8][8] = true
}

func drawCodewordsZigZag(grid, isFunc [][]bool, codewords []byte) {
	size := len(grid)
	bitIdx := 0
	totalBits := len(codewords) * 8

	for right := size - 1; right >= 1; right -= 2 {
		if right == 6 {
			right = 5
		}
		upward := ((right + 1) & 2) == 0
		for vert := 0; vert < size; vert++ {
			r := vert
			if upward {
				r = size - 1 - vert
			}
			for j := 0; j < 2; j++ {
				c := right - j
				if isFunc[r][c] {
					continue
				}
				dark := false
				if bitIdx < totalBits {
					dark = ((codewords[bitIdx>>3] >> (7 - (bitIdx & 7))) & 1) != 0
					bitIdx++
				}
				grid[r][c] = dark
			}
		}
	}
}

func applyMask(grid, isFunc [][]bool, mask int) {
	size := len(grid)
	for r := 0; r < size; r++ {
		for c := 0; c < size; c++ {
			if isFunc[r][c] {
				continue
			}
			var invert bool
			switch mask {
			case 0:
				invert = (r+c)%2 == 0
			case 1:
				invert = r%2 == 0
			case 2:
				invert = c%3 == 0
			case 3:
				invert = (r+c)%3 == 0
			case 4:
				invert = (r/2+c/3)%2 == 0
			case 5:
				invert = (r*c)%2+(r*c)%3 == 0
			case 6:
				invert = ((r*c)%2+(r*c)%3)%2 == 0
			case 7:
				invert = ((r+c)%2+(r*c)%3)%2 == 0
			}
			if invert {
				grid[r][c] = !grid[r][c]
			}
		}
	}
}

func computeMaskPenalty(grid [][]bool) int {
	n := len(grid)
	penalty := 0

	// Rule 1: runs of >=5 same-color modules in rows & cols
	scoreRuns := func(get func(i int) bool) {
		runColor := get(0)
		runLen := 1
		for i := 1; i < n; i++ {
			c := get(i)
			if c == runColor {
				runLen++
				if runLen == 5 {
					penalty += 3
				} else if runLen > 5 {
					penalty++
				}
			} else {
				runColor = c
				runLen = 1
			}
		}
	}
	for r := 0; r < n; r++ {
		row := r
		scoreRuns(func(c int) bool { return grid[row][c] })
	}
	for c := 0; c < n; c++ {
		col := c
		scoreRuns(func(r int) bool { return grid[r][col] })
	}

	// Rule 2: 2x2 blocks of same color
	for r := 0; r < n-1; r++ {
		for c := 0; c < n-1; c++ {
			v := grid[r][c]
			if grid[r][c+1] == v && grid[r+1][c] == v && grid[r+1][c+1] == v {
				penalty += 3
			}
		}
	}

	// Rule 4: dark/light balance
	darkCount := 0
	for r := 0; r < n; r++ {
		for c := 0; c < n; c++ {
			if grid[r][c] {
				darkCount++
			}
		}
	}
	total := n * n
	k := (absInt(darkCount*20-total*10) + total - 1) / total
	if k > 0 {
		penalty += (k - 1) * 10
	}
	return penalty
}

func cloneBoolGrid(src [][]bool) [][]bool {
	out := make([][]bool, len(src))
	for i := range src {
		row := make([]bool, len(src[i]))
		copy(row, src[i])
		out[i] = row
	}
	return out
}

func absInt(v int) int {
	if v < 0 {
		return -v
	}
	return v
}
