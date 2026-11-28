package crawl

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"time"
)

// CommentCounts is the per-book comment totals from the dedicated
// comment-count endpoint. The mobile detail page renders a "载入中"
// placeholder for its comment block, so the DOM never carries the real
// numbers — the API is the only source (sfacg-endpoints.md §6:
// GET book.sfacg.com/ajax/ashx/Common.ashx?op=getcomment, one book per
// request). The first ShortComments entry is a site notice
// (CommentID=0) and must be ignored when the list is ever parsed.
type CommentCounts struct {
	Short int64
	Long  int64
}

// FetchCommentCounts asks op=getcomment for the book's short/long comment
// totals. status 200 gates the response; counts are exact integers.
func FetchCommentCounts(ctx context.Context, client *http.Client, l *Limiter, nid int64, foreground bool) (CommentCounts, error) {
	var (
		cc   CommentCounts
		ferr error
	)
	err := l.Submit(ctx, foreground, func() {
		req, err := http.NewRequestWithContext(ctx, http.MethodGet,
			"https://book.sfacg.com/ajax/ashx/Common.ashx?op=getcomment&nid="+
				strconv.FormatInt(nid, 10)+"&_"+strconv.FormatInt(time.Now().Unix(), 10), nil)
		if err != nil {
			ferr = err
			return
		}
		req.Header.Set("User-Agent",
			"Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 Mobile Safari/537.36")
		req.Header.Set("Referer", "https://book.sfacg.com/Novel/"+strconv.FormatInt(nid, 10)+"/")
		resp, err := client.Do(req)
		if err != nil {
			ferr = err
			return
		}
		defer resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			ferr = fmt.Errorf("getcomment: status %d", resp.StatusCode)
			return
		}
		body, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
		if err != nil {
			ferr = err
			return
		}
		var j struct {
			Status          int   `json:"status"`
			ShortCommentNum int64 `json:"ShortCommentNum"`
			LongCommentNum  int64 `json:"LongCommentNum"`
		}
		if err := json.Unmarshal(body, &j); err != nil {
			ferr = fmt.Errorf("getcomment: parse: %w", err)
			return
		}
		if j.Status != 200 {
			ferr = fmt.Errorf("getcomment: status %d", j.Status)
			return
		}
		cc.Short, cc.Long = j.ShortCommentNum, j.LongCommentNum
	})
	if err == nil {
		err = ferr
	}
	return cc, err
}
