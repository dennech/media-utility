# Компоненты Media Utility

Media Utility использует отдельные программы для загрузки и конвертации. Их лицензии находятся в этой папке.

| Компонент | Версия | Исходный проект |
| --- | --- | --- |
| yt-dlp | 2026.12.12, официальный Unix zipapp со встроенным EJS | https://github.com/yt-dlp/yt-dlp |
| CPython | 3.13.18, сборка 20261215 с OpenSSL 3.5.10 и xz 5.8.5 | https://github.com/astral-sh/python-build-standalone |
| Deno | 2.9.10 | https://github.com/denoland/deno |
| FFmpeg и ffprobe | 8.1.4 + исправления ветки release/8.1 (c9f829d653), без сетевых протоколов, GPL версии 2 или новее | https://ffmpeg.org/ |
| x264 | b35605ace3ddf7c1a5d67a2eb553f034aef41d55, GPL версии 2 или новее | https://code.videolan.org/videolan/x264 |
| Корневые сертификаты Mozilla | 113 сертификатов, MPL 2.0 | [Архив проекта curl](https://curl.se/docs/caextract.html) |

В файле `Engine/ca-roots.pem` собраны сертификаты, общие для списков от [5 ноября](https://curl.se/ca/cacert-2026-11-05.pem) и [3 декабря 2026 года](https://curl.se/ca/cacert-2026-12-03.pem). Сценарий сборки сортирует и сохраняет их в формате PEM. Текст лицензии находится в `Mozilla-MPL-2.0.txt`.

Архив с полными исходниками FFmpeg и x264 и сценарием сборки приложен к каждому выпуску. Условия MIT относятся к коду самого приложения. [Выпуски Media Utility](https://github.com/dennech/media-utility/releases)
