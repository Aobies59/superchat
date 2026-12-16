package service

import (
	"context"
	"errors"
	"image"
	_ "image/gif"
	_ "image/jpeg"
	_ "image/png"
	"mime"
	"net/http"
	"os"
	"path/filepath"
	"strings"

	"maunium.net/go/mautrix/event"
	"maunium.net/go/mautrix/id"
)

type SendFileParams struct {
	RoomID id.RoomID `json:"room_id"`
	// A file the app wrote or the user picked; it is copied, so the app may delete it after.
	Path string `json:"path"`
	// The name shown to the other side; defaults to the file's own name.
	Name    string     `json:"name,omitempty"`
	Caption string     `json:"caption,omitempty"`
	ReplyTo id.EventID `json:"reply_to,omitempty"`
}

// SendFile sends an image, video, audio clip or other file, with an optional caption.
func (svc *Service) SendFile(ctx context.Context, p SendFileParams) (id.EventID, error) {
	info, err := os.Stat(p.Path)
	if err != nil {
		return "", err
	} else if info.IsDir() {
		return "", errors.New("can't send a folder")
	}
	name := p.Name
	if name == "" {
		name = filepath.Base(p.Path)
	}
	mimeType := detectMIME(p.Path, name)
	mxc, err := svc.Store.ImportMedia(ctx, p.Path, mimeType, name)
	if err != nil {
		return "", err
	}
	content := &event.MessageEventContent{
		MsgType:  event.MsgFile,
		Body:     name,
		FileName: name,
		URL:      mxc,
		Info:     &event.FileInfo{MimeType: mimeType, Size: int(info.Size())},
	}
	switch {
	case strings.HasPrefix(mimeType, "image/"):
		content.MsgType = event.MsgImage
		if f, err := os.Open(p.Path); err == nil {
			if cfg, _, err := image.DecodeConfig(f); err == nil {
				content.Info.Width, content.Info.Height = cfg.Width, cfg.Height
			}
			f.Close()
		}
	case strings.HasPrefix(mimeType, "video/"):
		content.MsgType = event.MsgVideo
	case strings.HasPrefix(mimeType, "audio/"):
		content.MsgType = event.MsgAudio
	}
	// A body that differs from the file name is the caption.
	if p.Caption != "" {
		content.Body = p.Caption
	}
	if p.ReplyTo != "" {
		content.RelatesTo = (&event.RelatesTo{}).SetReplyTo(p.ReplyTo)
	}
	return svc.sendAsMe(ctx, p.RoomID, event.EventMessage, content)
}

func detectMIME(path, name string) string {
	if t := mime.TypeByExtension(strings.ToLower(filepath.Ext(name))); t != "" {
		return strings.SplitN(t, ";", 2)[0]
	}
	f, err := os.Open(path)
	if err != nil {
		return "application/octet-stream"
	}
	defer f.Close()
	buf := make([]byte, 512)
	n, _ := f.Read(buf)
	return strings.SplitN(http.DetectContentType(buf[:n]), ";", 2)[0]
}
