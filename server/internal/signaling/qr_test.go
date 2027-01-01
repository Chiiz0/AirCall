package signaling

import (
	"fmt"
	"image"
	"image/color"
	"image/png"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestQRCodeMatrixFinderPatternsAndTerminalRender(t *testing.T) {
	samples := []string{
		"cellbridge://enroll?code=CB-1111",
		"cellbridge://enroll?server=https%3A%2F%2F198.51.100.9%3A8443&code=CB-1234-5678-ABCD-EF01",
		"cellbridge://enroll?ca_fp=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef&code=CB-1234-5678-ABCD-EF01&server=https%3A%2F%2Fbridge.cellbridge.example.com%3A8443",
		"cellbridge://enroll?ca_fp=fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210&code=CB-AAAA-BBBB-CCCC-DDDD&server=https%3A%2F%2Fultra-long-subdomain-gateway.cellbridge-production.example.org%3A8443&extra=v10test1234567890",
	}

	dumpDir := os.Getenv("CELLBRIDGE_QR_DUMP_DIR")
	for idx, s := range samples {
		grid, err := EncodeQRMatrix(s)
		if err != nil {
			t.Fatalf("EncodeQRMatrix(#%d): %v", idx, err)
		}
		n := len(grid)
		// Verify 7x7 finder corners (0,0), (0,n-7), (n-7,0) have dark outer border & dark 3x3 center
		for _, origin := range [][2]int{{0, 0}, {0, n - 7}, {n - 7, 0}} {
			or, oc := origin[0], origin[1]
			if !grid[or][oc] || !grid[or+6][oc+6] || !grid[or+3][oc+3] || grid[or+1][oc+1] {
				t.Fatalf("corrupted finder pattern at (%d,%d) for sample #%d", or, oc, idx)
			}
		}

		rendered, err := RenderTerminalQR(s)
		if err != nil || !strings.Contains(rendered, "█") {
			t.Fatalf("RenderTerminalQR(#%d) failed: err=%v", idx, err)
		}

		if dumpDir != "" {
			scale, quiet := 8, 4
			dim := (n + quiet*2) * scale
			img := image.NewRGBA(image.Rect(0, 0, dim, dim))
			for y := 0; y < dim; y++ {
				for x := 0; x < dim; x++ {
					img.Set(x, y, color.White)
				}
			}
			for r := 0; r < n; r++ {
				for c := 0; c < n; c++ {
					if grid[r][c] {
						for dy := 0; dy < scale; dy++ {
							for dx := 0; dx < scale; dx++ {
								img.Set((c+quiet)*scale+dx, (r+quiet)*scale+dy, color.Black)
							}
						}
					}
				}
			}
			f, err := os.Create(filepath.Join(dumpDir, fmt.Sprintf("qr_%d.png", idx)))
			if err != nil {
				t.Fatal(err)
			}
			if err := png.Encode(f, img); err != nil {
				_ = f.Close()
				t.Fatal(err)
			}
			_ = f.Close()
		}
	}
}
