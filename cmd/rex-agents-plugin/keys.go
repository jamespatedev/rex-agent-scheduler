package main

// splitKeys turns terminal input into the panel's keys: "up", "down", "enter", or the character typed ("r", "q").
// Escape sequences it doesn't use (other arrows, function keys, mouse reports) are skipped whole, so their bytes
// don't turn into letters.
func splitKeys(p []byte) []string {
	var keys []string
	for i := 0; i < len(p); {
		b := p[i]
		switch {
		case b == 0x1b && i+1 < len(p) && (p[i+1] == '[' || p[i+1] == 'O'):
			// CSI (ESC [) or SS3 (ESC O): parameters, then one final byte from 0x40 to 0x7e.
			j := i + 2
			for j < len(p) && (p[j] < 0x40 || p[j] > 0x7e) {
				j++
			}
			if j >= len(p) {
				return keys // cut off
			}
			switch p[j] {
			case 'A':
				keys = append(keys, "up")
			case 'B':
				keys = append(keys, "down")
			}
			i = j + 1
		case b == 0x1b:
			i++ // a lone escape
		case b == '\r' || b == '\n':
			keys = append(keys, "enter")
			i++
			if b == '\r' && i < len(p) && p[i] == '\n' {
				i++
			}
		case b >= 0x20 && b < 0x7f:
			keys = append(keys, string(b))
			i++
		default:
			i++ // other control characters, and UTF-8 (no key uses it)
		}
	}
	return keys
}
