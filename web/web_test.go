package web

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/CodeSyncr/nimbus-native/layout"
	"github.com/CodeSyncr/nimbus-native/plugin"
	"github.com/CodeSyncr/nimbus-native/router"
	"github.com/CodeSyncr/nimbus-native/ui"
	"github.com/CodeSyncr/nimbus-native/ui/render"
)

type ordersPage struct{}

func (ordersPage) Head() router.Head {
	return router.Head{Title: "Orders", Description: "Every order, newest first."}
}

func (ordersPage) Render(c *ui.Ctx) ui.Component {
	q := ui.UseQuery(c, "orders", func(ctx context.Context) ([]string, error) {
		time.Sleep(30 * time.Millisecond) // data the HTML must wait for
		return []string{"Asha Rao", "Vikram Shah"}, nil
	})
	if !q.Loaded {
		return ui.Spinner(ui.Style{})
	}
	rows := []ui.Component{}
	for i, name := range q.Data {
		rows = append(rows, router.Link(fmt.Sprintf("/orders/%d", i+1), ui.Style{}, ui.Text(name, ui.Style{})).TestID(fmt.Sprint("row-", i+1)))
	}
	return ui.View(ui.Style{Gap: 8}, rows...)
}

type orderPage struct{ ID int }

func (p orderPage) Head() router.Head { return router.Head{Title: fmt.Sprintf("Order #%d", p.ID)} }

func (p orderPage) Render(c *ui.Ctx) ui.Component {
	n, setN := ui.State(c, 0)
	return ui.View(ui.Style{},
		ui.Text(fmt.Sprintf("Order %d, tapped %d", p.ID, n), ui.Style{FontWeight: 700}).TestID("detail"),
		ui.Pressable(func() { setN(n + 1) }, ui.Style{Padding: ui.All(8)}, ui.Text("Tap", ui.Style{})).TestID("tap"),
	)
}

type shell struct {
	path string
	page ui.Component
}

func (s shell) Render(c *ui.Ctx) ui.Component {
	return ui.View(ui.Style{Grow: 1}, ui.Text("Shop", ui.Style{FontSize: 20}).TestID("brand"), ui.C(s.page))
}

func testSite(t *testing.T) *httptest.Server {
	t.Helper()
	router.Register(router.Table{
		{Pattern: "/orders", New: func(router.Params) (ui.Component, bool) { return ordersPage{}, true }},
		{Pattern: "/orders/:id", New: func(p router.Params) (ui.Component, bool) {
			id, ok := p.Int("id")
			return orderPage{id}, ok
		}},
	})
	srv := httptest.NewServer(Handler(Options{SiteName: "Shop", Home: "/orders",
		Layout: func(path string, page ui.Component) ui.Component { return shell{path, page} }}))
	t.Cleanup(srv.Close)
	return srv
}

func get(t *testing.T, url string) (*http.Response, string) {
	t.Helper()
	c := &http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	r, err := c.Get(url)
	if err != nil {
		t.Fatal(err)
	}
	defer r.Body.Close()
	b, _ := io.ReadAll(r.Body)
	return r, string(b)
}

func TestCanvasCommandsAreNumbers(t *testing.T) {
	out := newTranslator().op(&render.Draw{Tag: 1, W: 24, H: 24, Cmds: []uint8{render.DrawMoveTo, render.DrawLineTo}, Nums: []float32{1, 2, 3, 4}})
	b, err := json.Marshal(out)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(b), `\"k\":[0,1]`) {
		t.Fatalf("draw = %s", b)
	}
}

func TestServerRendering(t *testing.T) {
	srv := testSite(t)
	r, body := get(t, srv.URL+"/orders")
	if r.StatusCode != 200 {
		t.Fatalf("status %d", r.StatusCode)
	}
	for _, want := range []string{
		"<title>Orders · Shop</title>",
		`<meta name="description" content="Every order, newest first.">`,
		`<link rel="canonical" href="` + srv.URL + `/orders">`,
		">Shop</div>",                  // the layout
		">Asha Rao</div>",              // data the page waited for
		`href="/orders/2"`,             // links crawlers can follow
		`data-testid="row-1"`,          // attributes
		"display:flex;flex-direction:", // layout as CSS
		`<script src="/_nn/host.js?v=` + hostVersion + `" data-session="`,
	} {
		if !strings.Contains(body, want) {
			t.Errorf("page lacks %s", want)
		}
	}
	if strings.Contains(body, `class="sp"`) {
		t.Error("the page went out with its spinner, before its data")
	}

	if r, _ := get(t, srv.URL+"/"); r.StatusCode != http.StatusFound || r.Header.Get("Location") != "/orders" {
		t.Errorf("home: %d %s", r.StatusCode, r.Header.Get("Location"))
	}
	if r, body := get(t, srv.URL+"/nope"); r.StatusCode != 404 || !strings.Contains(body, "Page not found") || !strings.Contains(body, "noindex") {
		t.Errorf("missing page: %d", r.StatusCode)
	}
	if _, body := get(t, srv.URL+"/sitemap.xml"); !strings.Contains(body, "<loc>"+srv.URL+"/orders</loc>") || strings.Contains(body, ":id") {
		t.Errorf("sitemap:\n%s", body)
	}
	if _, body := get(t, srv.URL+"/robots.txt"); !strings.Contains(body, "Sitemap: "+srv.URL+"/sitemap.xml") {
		t.Errorf("robots.txt:\n%s", body)
	}
	if r, body := get(t, srv.URL+"/_nn/host.js"); r.StatusCode != 200 || !strings.Contains(body, "EventSource") {
		t.Error("no host script")
	}
}

// A tap travels to the session and the change comes back on the stream; a
// link's tap navigates, with the browser told the new address.
func TestLiveSession(t *testing.T) {
	srv := testSite(t)
	_, body := get(t, srv.URL+"/orders/7")
	sid := regexp.MustCompile(`data-session="([0-9a-f]+)"`).FindStringSubmatch(body)[1]
	tagOf := func(html, id string) int {
		m := regexp.MustCompile(`data-t="(\d+)"[^>]*data-testid="` + id + `"`).FindStringSubmatch(html)
		if m == nil {
			t.Fatalf("no %s in %s", id, html)
		}
		var n int
		fmt.Sscan(m[1], &n)
		return n
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	req, _ := http.NewRequestWithContext(ctx, "GET", srv.URL+"/_nn/events?s="+sid, nil)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	events := make(chan string, 32)
	go func() {
		sc := bufio.NewScanner(resp.Body)
		sc.Buffer(make([]byte, 1<<20), 1<<20)
		for sc.Scan() {
			if data, ok := strings.CutPrefix(sc.Text(), "data: "); ok {
				events <- data
			}
		}
	}()
	waitFor := func(substr string) string {
		t.Helper()
		deadline := time.After(3 * time.Second)
		for {
			select {
			case e := <-events:
				if strings.Contains(e, substr) {
					return e
				}
			case <-deadline:
				t.Fatalf("no event with %q", substr)
				return ""
			}
		}
	}
	post := func(m map[string]any) {
		b, _ := json.Marshal(m)
		r, err := http.Post(srv.URL+"/_nn/send?s="+sid, "application/json", strings.NewReader(string(b)))
		if err != nil || r.StatusCode != http.StatusNoContent {
			t.Fatalf("send: %v %v", err, r)
		}
	}

	waitFor(`"s":[`) // the style parts, first
	post(map[string]any{"t": "viewport", "w": 400, "h": 700, "scale": 2})
	post(map[string]any{"t": "press", "tag": tagOf(body, "tap")})
	waitFor("Order 7, tapped 1")

	// Back to the list through the browser's history, then a link.
	post(map[string]any{"t": "navigate", "path": "/orders"})
	list := waitFor("Asha Rao")
	m := regexp.MustCompile(`"a":\[(\d+),"data-testid","row-2"\]`).FindStringSubmatch(list)
	if m == nil {
		t.Fatalf("no row-2 in %s", list)
	}
	var row int
	fmt.Sscan(m[1], &row)
	post(map[string]any{"t": "press", "tag": row})
	nav := waitFor(`"nav"`)
	if !strings.Contains(nav, `"path":"/orders/2","title":"Order #2 · Shop","push":true`) || !strings.Contains(nav, "Order 2, tapped 0") {
		t.Fatalf("link tap: %s", nav)
	}
	if r, _ := http.Post(srv.URL+"/_nn/send?s=nope", "application/json", strings.NewReader(`{"t":"press"}`)); r.StatusCode != http.StatusGone {
		t.Errorf("unknown session: %d", r.StatusCode)
	}
}

type pastePage struct{}

func (pastePage) Render(c *ui.Ctx) ui.Component {
	text, setText := ui.State(c, "waiting")
	ui.Effect(c, func(ctx context.Context) func() {
		go func() {
			r, err := plugin.Call[struct {
				Text string `json:"text"`
			}](ctx, "testclip", "get", map[string]int{"n": 1})
			if err != nil {
				setText("error " + err.Error())
				return
			}
			setText("pasted " + r.Text)
		}()
		return nil
	}, ui.Once)
	return ui.Text(text, ui.Style{})
}

// A plugin call made during a page's first render goes to the page once it
// connects, and the page's answer comes back to the waiting call.
func TestPluginInBrowser(t *testing.T) {
	plugin.RegisterWeb("testclip", `NN.plugin("testclip", {})`)
	router.Register(router.Table{
		{Pattern: "/paste", New: func(router.Params) (ui.Component, bool) { return pastePage{}, true }},
	})
	srv := httptest.NewServer(Handler(Options{SiteName: "Shop"}))
	t.Cleanup(srv.Close)

	if r, body := get(t, srv.URL+"/_nn/plugin/testclip.js"); r.StatusCode != 200 || !strings.Contains(body, `NN.plugin("testclip"`) {
		t.Fatalf("plugin script: %d %s", r.StatusCode, body)
	}
	if r, _ := get(t, srv.URL+"/_nn/plugin/nope.js"); r.StatusCode != 404 {
		t.Fatalf("unknown plugin script: %d", r.StatusCode)
	}

	_, body := get(t, srv.URL+"/paste")
	sid := regexp.MustCompile(`data-session="([0-9a-f]+)"`).FindStringSubmatch(body)[1]
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	req, _ := http.NewRequestWithContext(ctx, "GET", srv.URL+"/_nn/events?s="+sid, nil)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	sc := bufio.NewScanner(resp.Body)
	next := func(substr string) string {
		t.Helper()
		for sc.Scan() {
			if data, ok := strings.CutPrefix(sc.Text(), "data: "); ok && strings.Contains(data, substr) {
				return data
			}
		}
		t.Fatalf("no event with %q", substr)
		return ""
	}

	var call struct{ P pluginCall }
	if err := json.Unmarshal([]byte(next(`"p":`)), &call); err != nil {
		t.Fatal(err)
	}
	if call.P.Plugin != "testclip" || call.P.Method != "get" || string(call.P.Args) != `{"n":1}` {
		t.Fatalf("call = %+v", call.P)
	}
	b, _ := json.Marshal(map[string]any{"id": call.P.ID, "value": map[string]string{"text": "NOVA-4821"}})
	if r, err := http.Post(srv.URL+"/_nn/result?s="+sid, "application/json", strings.NewReader(string(b))); err != nil || r.StatusCode != http.StatusNoContent {
		t.Fatalf("result: %v %v", err, r)
	}
	http.Post(srv.URL+"/_nn/send?s="+sid, "application/json", strings.NewReader(`{"t":"viewport","w":400,"h":700,"scale":2}`))
	next("pasted NOVA-4821")
}

type copyPage struct{}

func (copyPage) Render(c *ui.Ctx) ui.Component {
	return ui.Button{Label: "Copy code", Copies: "MONSOON-25", OnPress: func() {}}
}

// A Copies text rides on the page, for the browser to copy inside the tap.
func TestCopiesInPage(t *testing.T) {
	router.Register(router.Table{
		{Pattern: "/gift", New: func(router.Params) (ui.Component, bool) { return copyPage{}, true }},
	})
	srv := httptest.NewServer(Handler(Options{SiteName: "Shop"}))
	t.Cleanup(srv.Close)
	if _, body := get(t, srv.URL+"/gift"); !strings.Contains(body, `data-copy="MONSOON-25"`) {
		t.Fatalf("no data-copy in %s", body)
	}
}

type scrollPage struct{}

func (scrollPage) Render(c *ui.Ctx) ui.Component {
	return ui.Scroll(ui.Style{Grow: 1}, ui.Text("A long menu", ui.Style{}))
}

// The browser lays out, so the scroll view's overflow comes from its Scroll
// op alone; without it, a long page can't scroll.
func TestScrollInPage(t *testing.T) {
	router.Register(router.Table{
		{Pattern: "/menu", New: func(router.Params) (ui.Component, bool) { return scrollPage{}, true }},
	})
	srv := httptest.NewServer(Handler(Options{SiteName: "Shop"}))
	t.Cleanup(srv.Close)
	if _, body := get(t, srv.URL+"/menu"); !strings.Contains(body, "overflow-y:auto") {
		t.Fatalf("scroll view can't scroll in %s", body)
	}
}

// The push plugin's worker covers the whole site from under /_nn/.
func TestServiceWorker(t *testing.T) {
	srv := httptest.NewServer(Handler(Options{}))
	t.Cleanup(srv.Close)
	res, err := http.Get(srv.URL + "/_nn/sw.js")
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != 200 || res.Header.Get("Service-Worker-Allowed") != "/" || !strings.HasPrefix(res.Header.Get("Content-Type"), "text/javascript") {
		t.Fatalf("%d %v", res.StatusCode, res.Header)
	}
}

// Left and Right are start and end, as in the Go engine, so a
// right-to-left subtree mirrors in the browser too.
func TestLayoutCSSIsLogical(t *testing.T) {
	css := layoutCSS(render.KindView, layout.Style{Dir: layout.RTL, Padding: layout.Edges{Left: 4, Top: 1, Right: 2, Bottom: 3},
		Position: layout.Absolute, Left: layout.Pt(10)})
	for _, want := range []string{"direction:rtl;", "padding-block:1px 3px;", "padding-inline:4px 2px;", "inset-inline-start:10px;"} {
		if !strings.Contains(css, want) {
			t.Errorf("%q has no %q", css, want)
		}
	}
	if strings.Contains(css, "left:") {
		t.Errorf("%q uses a physical side", css)
	}
}
