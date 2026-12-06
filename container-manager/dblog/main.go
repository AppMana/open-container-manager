// Command dblog is a Docker log driver plugin that stores container output
// the way Synology Container Manager's built-in "db" driver does: one SQLite
// FTS4 database per container at <data-root>/containers/<id>/log.db, which
// Container Manager's web interface reads directly. It also serves
// `docker logs` from that database.
package main

import (
	"context"
	"database/sql"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"sync"
	"syscall"
	"time"

	"github.com/containerd/fifo"
	"github.com/docker/docker/api/types/plugins/logdriver"
	protoio "github.com/gogo/protobuf/io"
	_ "github.com/mattn/go-sqlite3"
)

const (
	socketPath = "/run/docker/plugins/db.sock"
	// timeLayout is the fixed-width RFC 3339 form Synology's driver writes,
	// e.g. 2026-12-06T04:54:51.101076990Z.
	timeLayout = "2006-01-02T15:04:05.000000000Z"
	schema     = `CREATE VIRTUAL TABLE IF NOT EXISTS log USING fts4(text, stream, created, tokenize=porter, notindexed=stream, notindexed=created)`
	maxFrame   = 1 << 20
	flushEvery = 200 * time.Millisecond
	flushRows  = 512
)

// containersDir is where the plugin sees <data-root>/containers.
var containersDir = envOr("DBLOG_CONTAINERS_DIR", "/containers")

func envOr(k, def string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return def
}

type info struct {
	ContainerID string `json:"ContainerID"`
}

type readConfig struct {
	Since  time.Time `json:"Since"`
	Until  time.Time `json:"Until"`
	Tail   int       `json:"Tail"`
	Follow bool      `json:"Follow"`
}

type stream struct {
	id     string
	done   chan struct{}
	closed chan struct{}
}

type driver struct {
	mu      sync.Mutex
	streams map[string]*stream // keyed by FIFO path
	active  map[string]int     // container id -> live writers
}

func dbPath(id string) (string, error) {
	if id == "" || filepath.Base(id) != id {
		return "", fmt.Errorf("invalid container id %q", id)
	}
	return filepath.Join(containersDir, id, "log.db"), nil
}

func openDB(path string) (*sql.DB, error) {
	db, err := sql.Open("sqlite3", "file:"+path+"?_busy_timeout=10000")
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	if _, err := db.Exec(schema); err != nil {
		db.Close()
		return nil, err
	}
	return db, nil
}

func (d *driver) startLogging(file string, in info) error {
	path, err := dbPath(in.ContainerID)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	db, err := openDB(path)
	if err != nil {
		return fmt.Errorf("open %s: %w", path, err)
	}
	f, err := fifo.OpenFifo(context.Background(), file, syscall.O_RDONLY, 0o700)
	if err != nil {
		db.Close()
		return fmt.Errorf("open fifo %s: %w", file, err)
	}
	s := &stream{id: in.ContainerID, done: make(chan struct{}), closed: make(chan struct{})}
	d.mu.Lock()
	d.streams[file] = s
	d.active[in.ContainerID]++
	d.mu.Unlock()
	go d.consume(s, f, db, file)
	return nil
}

type row struct {
	text, stream, created string
}

func (d *driver) consume(s *stream, f io.ReadCloser, db *sql.DB, file string) {
	defer close(s.closed)
	defer db.Close()
	entries := make(chan row, 4096)
	go func() {
		defer close(entries)
		dec := protoio.NewUint32DelimitedReader(f, binary.BigEndian, maxFrame)
		defer dec.Close()
		var e logdriver.LogEntry
		for {
			e.Reset()
			if err := dec.ReadMsg(&e); err != nil {
				if !errors.Is(err, io.EOF) && !errors.Is(err, os.ErrClosed) {
					log.Printf("%s: read: %v", s.id, err)
				}
				return
			}
			text := string(e.Line)
			if !e.Partial || (e.PartialLogMetadata != nil && e.PartialLogMetadata.Last) {
				text += "\n"
			}
			entries <- row{
				text:    text,
				stream:  e.Source,
				created: time.Unix(0, e.TimeNano).UTC().Format(timeLayout),
			}
		}
	}()

	var batch []row
	flush := func() {
		if len(batch) == 0 {
			return
		}
		if err := insert(db, batch); err != nil {
			log.Printf("%s: write: %v", s.id, err)
		}
		batch = batch[:0]
	}
	tick := time.NewTicker(flushEvery)
	defer tick.Stop()
	for {
		select {
		case r, ok := <-entries:
			if !ok {
				flush()
				d.finish(file, s.id)
				return
			}
			batch = append(batch, r)
			if len(batch) >= flushRows {
				flush()
			}
		case <-tick.C:
			flush()
		}
	}
}

func insert(db *sql.DB, rows []row) error {
	tx, err := db.Begin()
	if err != nil {
		return err
	}
	st, err := tx.Prepare(`INSERT INTO log(text, stream, created) VALUES (?, ?, ?)`)
	if err != nil {
		tx.Rollback()
		return err
	}
	for _, r := range rows {
		if _, err := st.Exec(r.text, r.stream, r.created); err != nil {
			st.Close()
			tx.Rollback()
			return err
		}
	}
	st.Close()
	return tx.Commit()
}

func (d *driver) finish(file, id string) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if _, ok := d.streams[file]; ok {
		delete(d.streams, file)
		if d.active[id]--; d.active[id] <= 0 {
			delete(d.active, id)
		}
	}
}

func (d *driver) stopLogging(file string) {
	d.mu.Lock()
	s := d.streams[file]
	d.mu.Unlock()
	if s == nil {
		return
	}
	// dockerd closes its end of the FIFO; wait for the reader to drain it.
	select {
	case <-s.closed:
	case <-time.After(10 * time.Second):
	}
}

func (d *driver) isActive(id string) bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.active[id] > 0
}

type logRow struct {
	docid   int64
	text    string
	stream  string
	created time.Time
}

func query(db *sql.DB, after int64, tail int) ([]logRow, error) {
	var (
		rs  *sql.Rows
		err error
	)
	if tail > 0 && after == 0 {
		rs, err = db.Query(`SELECT docid, text, stream, created FROM (SELECT docid, text, stream, created FROM log ORDER BY docid DESC LIMIT ?) ORDER BY docid`, tail)
	} else {
		rs, err = db.Query(`SELECT docid, text, stream, created FROM log WHERE docid > ? ORDER BY docid LIMIT 5000`, after)
	}
	if err != nil {
		return nil, err
	}
	defer rs.Close()
	var out []logRow
	for rs.Next() {
		var r logRow
		var created string
		if err := rs.Scan(&r.docid, &r.text, &r.stream, &created); err != nil {
			return nil, err
		}
		r.created, _ = time.Parse(time.RFC3339Nano, created)
		out = append(out, r)
	}
	return out, rs.Err()
}

func (d *driver) readLogs(ctx context.Context, w io.Writer, in info, cfg readConfig) error {
	path, err := dbPath(in.ContainerID)
	if err != nil {
		return err
	}
	if _, err := os.Stat(path); errors.Is(err, os.ErrNotExist) && !cfg.Follow {
		return nil
	}
	db, err := openDB(path)
	if err != nil {
		return err
	}
	defer db.Close()

	enc := protoio.NewUint32DelimitedWriter(w, binary.BigEndian)
	flusher, _ := w.(http.Flusher)
	var last int64
	tail := cfg.Tail
	if tail == 0 {
		// Tail 0 asks for no history; follow then streams new lines only.
		if err := db.QueryRow(`SELECT IFNULL(MAX(docid), 0) FROM log`).Scan(&last); err != nil {
			return err
		}
		if !cfg.Follow {
			return nil
		}
	} else if tail < 0 {
		tail = 0
	}
	for {
		rows, err := query(db, last, tail)
		if err != nil {
			return err
		}
		tail = 0
		for _, r := range rows {
			last = r.docid
			if !cfg.Since.IsZero() && r.created.Before(cfg.Since) {
				continue
			}
			if !cfg.Until.IsZero() && r.created.After(cfg.Until) {
				return nil
			}
			// dockerd prints Line as is, so it keeps its stored newline.
			if err := enc.WriteMsg(&logdriver.LogEntry{Source: r.stream, TimeNano: r.created.UnixNano(), Line: []byte(r.text)}); err != nil {
				return err
			}
		}
		if flusher != nil {
			flusher.Flush()
		}
		if len(rows) == 5000 {
			continue
		}
		if !cfg.Follow {
			return nil
		}
		if !d.isActive(in.ContainerID) {
			// One more pass picks up rows flushed as the container stopped.
			more, err := query(db, last, 0)
			if err != nil || len(more) == 0 {
				return err
			}
			continue
		}
		select {
		case <-ctx.Done():
			return nil
		case <-time.After(250 * time.Millisecond):
		}
	}
}

func respond(w http.ResponseWriter, err error) {
	w.Header().Set("Content-Type", "application/vnd.docker.plugins.v1+json")
	res := map[string]string{}
	if err != nil {
		res["Err"] = err.Error()
	}
	json.NewEncoder(w).Encode(res)
}

func main() {
	log.SetFlags(0)
	d := &driver{streams: map[string]*stream{}, active: map[string]int{}}
	mux := http.NewServeMux()
	mux.HandleFunc("/Plugin.Activate", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/vnd.docker.plugins.v1+json")
		io.WriteString(w, `{"Implements":["LogDriver"]}`)
	})
	mux.HandleFunc("/LogDriver.StartLogging", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			File string `json:"File"`
			Info info   `json:"Info"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			respond(w, err)
			return
		}
		respond(w, d.startLogging(req.File, req.Info))
	})
	mux.HandleFunc("/LogDriver.StopLogging", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			File string `json:"File"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			respond(w, err)
			return
		}
		d.stopLogging(req.File)
		respond(w, nil)
	})
	mux.HandleFunc("/LogDriver.Capabilities", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/vnd.docker.plugins.v1+json")
		io.WriteString(w, `{"Cap":{"ReadLogs":true}}`)
	})
	mux.HandleFunc("/LogDriver.ReadLogs", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			Info   info       `json:"Info"`
			Config readConfig `json:"Config"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		w.Header().Set("Content-Type", "application/x-json-stream")
		if err := d.readLogs(r.Context(), w, req.Info, req.Config); err != nil {
			log.Printf("%s: read logs: %v", req.Info.ContainerID, err)
		}
	})

	os.Remove(socketPath)
	l, err := net.Listen("unix", socketPath)
	if err != nil {
		log.Fatal(err)
	}
	log.Printf("dblog listening on %s, containers in %s (pid %s)", socketPath, containersDir, strconv.Itoa(os.Getpid()))
	log.Fatal(http.Serve(l, mux))
}
