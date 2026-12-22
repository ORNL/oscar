package update

import "testing"

func TestCompareSemver(t *testing.T) {
	cases := []struct {
		a, b string
		want int
	}{
		{"4.5.24", "4.5.21", 1},
		{"4.6.0", "4.5.24", 1},
		{"4.5.24", "4.5.24-rc.1", 1},
		{"4.5.24-rc.1", "4.5.24", -1},
		{"4.5.20", "4.5.20", 0},
		{"v4.5.24", "4.5.24", 0},
		{"4.5.10", "4.5.9", 1},
	}
	for _, tc := range cases {
		got := CompareSemver(tc.a, tc.b)
		if (tc.want < 0 && got >= 0) || (tc.want == 0 && got != 0) || (tc.want > 0 && got <= 0) {
			t.Errorf("CompareSemver(%q, %q) = %d, want sign %d", tc.a, tc.b, got, tc.want)
		}
	}
}
