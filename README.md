Lyrics downloader extension for FCC: search and download .lrc lyrics
from NetEase Cloud Music and QQ Music, auto-matched to your music files.

How to use:
1. download FCC from https://github.com/feng5313/fcc
2. install this extension:
   - from market: open FCC -> setting -> extensions -> search,
     download fcc-extension-lrc-download
   - or as a local extension: setting -> extensions -> add local
     extension, select this directory
3. open context menu on a music file -> "下载歌词" (download lyrics)
   - the best match is downloaded automatically, written as <name>.lrc
     next to the music file, and the lyrics display refreshes

Script API (for other scripts / debug server):
- fcc.search_lyrics(music_path) -> candidate list (JSON string)
- fcc.download_lyrics_by_id(music_path, source, song_id) -> pick one
- fcc.download_lyrics(music_path) -> auto download best match
