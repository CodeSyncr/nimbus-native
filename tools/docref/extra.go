package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
)

var packageLine = regexp.MustCompile(`(?m)^package \w+$`)

// example is a complete program from the guide, as package main.
func example(dir, name string) (string, error) {
	b, err := os.ReadFile(filepath.Join(dir, name+".go"))
	if errors.Is(err, os.ErrNotExist) {
		return "", fmt.Errorf("%s has no example in %s", name, dir)
	}
	if err != nil {
		return "", err
	}
	src := packageLine.ReplaceAllString(strings.TrimSpace(string(b)), "package main")
	return fmt.Sprintf(`<h2 id="example">A complete example</h2>`+"\n"+
		`<pre data-file="%s.go"><code class="language-go">%s</code></pre>`+"\n", name, esc(src)), nil
}
