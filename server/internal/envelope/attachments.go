package envelope

import (
	"io"
	"os"
	"path/filepath"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/util"
)

// 附件归档常量。
const (
	// maxArchiveBytes 非临时图片附件归档到 inbox 目录的最大字节数（50 MiB）。
	maxArchiveBytes int64 = 50 * 1024 * 1024
	// inboxSubdirName 任务附件归档子目录名。
	inboxSubdirName = "inbox"
	// attachmentsSubdirName 归档附件文件子目录名。
	attachmentsSubdirName = "attachments"
	// screenshotAttachmentKey 截图在内联胶囊中的附件键名。
	screenshotAttachmentKey = "screenshot"
	// attachmentKindURL 链接类型附件标识（无需复制本地文件）。
	attachmentKindURL = "url"
	// defaultDirPerm 创建归档目录使用的默认权限。
	defaultDirPerm os.FileMode = 0o755
	// defaultFilePerm 创建归档文件使用的默认权限。
	defaultFilePerm os.FileMode = 0o644
)

// inboxDir 返回单条任务或补充消息的附件归档目录（<baseDir>/inbox/<id>）。
func inboxDir(baseDir, id string) string {
	return filepath.Join(baseDir, inboxSubdirName, id)
}

// hasAttachments 判断附件结构是否包含任何实质内容。
func hasAttachments(att *protocol.MessageAttachments) bool {
	if att == nil {
		return false
	}
	return att.AppName != nil ||
		att.BundleIdentifier != nil ||
		att.WindowTitle != nil ||
		(att.SelectedText != nil && *att.SelectedText != "") ||
		(att.ScreenshotPath != nil && *att.ScreenshotPath != "") ||
		len(att.Items) > 0 ||
		len(att.QuotedMessages) > 0
}

// ArchiveAttachments 将截图、临时附件与图片副本归档到 <baseDir>/inbox/<id>，并同步重映射消息片段中的路径。
func ArchiveAttachments(
	attachments *protocol.MessageAttachments,
	id string,
	baseDir string,
	segments []protocol.MessageSegment,
) (*protocol.MessageAttachments, []protocol.MessageSegment, error) {
	if !hasAttachments(attachments) {
		return nil, cloneSegments(segments), nil
	}

	inbox := inboxDir(baseDir, id)
	persisted := cloneAttachments(*attachments)
	persistedPathsByKey := make(map[string]string)

	if persisted.ScreenshotPath != nil && fileExists(*persisted.ScreenshotPath) {
		if err := os.MkdirAll(inbox, defaultDirPerm); err != nil {
			return nil, nil, err
		}
		dest := filepath.Join(inbox, screenshotFileName)
		if err := copyFileReplace(*persisted.ScreenshotPath, dest); err != nil {
			return nil, nil, err
		}
		persisted.ScreenshotPath = &dest
		persistedPathsByKey[screenshotAttachmentKey] = dest
	}

	if len(persisted.Items) > 0 {
		attachmentsDir := filepath.Join(inbox, attachmentsSubdirName)
		for i, item := range persisted.Items {
			if !shouldArchiveItem(item) {
				persistedPathsByKey[item.ID] = item.PathOrURL
				continue
			}
			if err := os.MkdirAll(attachmentsDir, defaultDirPerm); err != nil {
				return nil, nil, err
			}
			preferredName := sanitizeArchiveFileName(filepath.Base(item.PathOrURL), filepath.Ext(item.PathOrURL))
			dest := filepath.Join(attachmentsDir, preferredName)
			if fileExists(dest) {
				dest = filepath.Join(attachmentsDir, util.NewUUID()+"-"+preferredName)
			}
			if err := copyFileCreateExclusive(item.PathOrURL, dest); err != nil {
				return nil, nil, err
			}
			persisted.Items[i].PathOrURL = dest
			persisted.Items[i].IsTemporary = false
			persistedPathsByKey[item.ID] = dest
		}
	}

	persistedSegments := remapSegmentPaths(segments, persistedPathsByKey)
	return &persisted, persistedSegments, nil
}

func shouldArchiveItem(item protocol.AttachmentItem) bool {
	if item.Kind == attachmentKindURL || item.PathOrURL == "" {
		return false
	}
	info, err := os.Stat(item.PathOrURL)
	if err != nil || info.IsDir() {
		return false
	}
	if item.IsTemporary {
		return true
	}
	if item.Kind != attachmentKindImage {
		return false
	}
	return info.Size() > 0 && info.Size() <= maxArchiveBytes
}

func sanitizeArchiveFileName(base, ext string) string {
	if base == "" || base == "." || base == ".." || strings.ContainsAny(base, `/\`+"\x00") {
		if ext == "" || strings.ContainsAny(ext, `/\`+"\x00") {
			return util.NewUUID()
		}
		return util.NewUUID() + ext
	}
	return base
}

func copyFileReplace(srcPath, dstPath string) error {
	return copyFileWithFlags(srcPath, dstPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC)
}

func copyFileCreateExclusive(srcPath, dstPath string) error {
	return copyFileWithFlags(srcPath, dstPath, os.O_CREATE|os.O_WRONLY|os.O_EXCL)
}

func copyFileWithFlags(srcPath, dstPath string, flags int) error {
	src, err := os.Open(srcPath)
	if err != nil {
		return err
	}
	defer src.Close()

	dst, err := os.OpenFile(dstPath, flags, defaultFilePerm)
	if err != nil {
		return err
	}
	if _, err := io.Copy(dst, src); err != nil {
		_ = dst.Close()
		_ = os.Remove(dstPath)
		return err
	}
	return dst.Close()
}

func fileExists(path string) bool {
	if path == "" {
		return false
	}
	_, err := os.Stat(path)
	return err == nil
}

func remapSegmentPaths(segments []protocol.MessageSegment, pathsByKey map[string]string) []protocol.MessageSegment {
	if segments == nil {
		return nil
	}
	out := cloneSegments(segments)
	for i := range out {
		if out[i].Type != protocol.SegmentTypeToken || out[i].Token == nil || out[i].Token.AttachmentKey == nil {
			continue
		}
		permanentPath, ok := pathsByKey[*out[i].Token.AttachmentKey]
		if !ok {
			continue
		}
		tok := *out[i].Token
		if strPtrEqual(tok.Detail, tok.OpenPathOrURL) {
			p := permanentPath
			tok.Detail = &p
		}
		p := permanentPath
		tok.OpenPathOrURL = &p
		out[i].Token = &tok
	}
	return out
}

func cloneSegments(segments []protocol.MessageSegment) []protocol.MessageSegment {
	if segments == nil {
		return nil
	}
	out := make([]protocol.MessageSegment, len(segments))
	for i, seg := range segments {
		copied := protocol.MessageSegment{Type: seg.Type}
		if seg.Text != nil {
			s := *seg.Text
			copied.Text = &s
		}
		if seg.Token != nil {
			tok := *seg.Token
			copied.Token = &tok
		}
		out[i] = copied
	}
	return out
}

func cloneAttachments(att protocol.MessageAttachments) protocol.MessageAttachments {
	out := att
	if att.Items != nil {
		out.Items = append([]protocol.AttachmentItem(nil), att.Items...)
	}
	if att.QuotedMessages != nil {
		out.QuotedMessages = append([]protocol.QuotedMessage(nil), att.QuotedMessages...)
	}
	return out
}

func strPtrEqual(a, b *string) bool {
	if a == nil && b == nil {
		return true
	}
	if a == nil || b == nil {
		return false
	}
	return *a == *b
}
