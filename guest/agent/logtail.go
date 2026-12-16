package main

import (
	"bytes"
	"io"
	"os"
)

const (
	defaultLogTailLines = 400
	maxLogTailLines     = 5000
	maxLogTailBytes     = 4 << 20
	logTailChunk        = 32 << 10
)

// readLogTail читает с конца файла только последние maxLines строк и не
// загружает весь лог в память: экран лога в приложении опрашивает его каждую
// секунду, а лог контейнера может вырасти до многих мегабайт.
// Отсутствующий файл — это ещё пустой лог, а не ошибка.
func readLogTail(path string, maxLines int) ([]byte, error) {
	if maxLines <= 0 {
		return nil, nil
	}
	file, err := os.Open(path)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, nil
		}
		return nil, err
	}
	defer file.Close()

	info, err := file.Stat()
	if err != nil {
		return nil, err
	}
	size := info.Size()
	if size <= 0 {
		return nil, nil
	}

	var buf []byte
	pos := size
	newlines := 0
	for pos > 0 && newlines <= maxLines && len(buf) < maxLogTailBytes {
		start := pos - logTailChunk
		if start < 0 {
			start = 0
		}
		chunk := make([]byte, pos-start)
		if _, err := file.ReadAt(chunk, start); err != nil && err != io.EOF {
			return nil, err
		}
		buf = append(chunk, buf...)
		newlines += bytes.Count(chunk, []byte{'\n'})
		pos = start
	}
	if pos > 0 {
		// Начало буфера могло попасть в середину строки — отрезаем огрызок.
		if i := bytes.IndexByte(buf, '\n'); i >= 0 {
			buf = buf[i+1:]
		} else {
			buf = nil
		}
	}
	return tailLines(buf, maxLines), nil
}

// tailLines возвращает последние maxLines строк из data (строки с '\n'
// сохраняются как есть).
func tailLines(data []byte, maxLines int) []byte {
	if maxLines <= 0 || len(data) == 0 {
		return nil
	}
	end := len(data)
	if data[end-1] == '\n' {
		end--
	}
	start := end
	lines := 1
	for start > 0 {
		if data[start-1] == '\n' {
			if lines == maxLines {
				break
			}
			lines++
		}
		start--
	}
	return data[start:]
}
