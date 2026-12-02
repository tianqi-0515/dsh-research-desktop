"""视频转文字：优先抓字幕，没有字幕就用 faster-whisper 本地转写。

由 DSH 插件 rd_video 调用，结果以 JSON 写入 --out 指定的文件。
用法：
  python video_tool.py --input <网址或本地文件> [--mode auto|subtitle|transcribe]
                       [--language zh|auto] [--out result.json] [--max-chars 20000]
"""

import argparse
import json
import os
import re
import shutil
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
PYLIBS = os.path.join(HERE, 'pylibs')
if os.path.isdir(PYLIBS):
    sys.path.insert(0, PYLIBS)

MODEL_DIR = os.path.join(HERE, 'models', 'small')

SUBTITLE_LANGS = ['zh-Hans', 'zh-CN', 'zh', 'zh-Hant', 'ai-zh', 'en', 'en-US']


def log(message):
    print(message, file=sys.stderr, flush=True)


def parse_srt(path):
    """把 SRT 解析成 [{start, end, text}]，丢掉纯样式行。"""
    with open(path, 'r', encoding='utf-8', errors='ignore') as handle:
        raw = handle.read()
    blocks = re.split(r'\r?\n\s*\r?\n', raw.strip())
    segments = []
    pattern = re.compile(r'(\d+):(\d+):(\d+)[,.](\d+)\s*-->\s*(\d+):(\d+):(\d+)[,.](\d+)')

    def to_seconds(hour, minute, second, milli):
        return int(hour) * 3600 + int(minute) * 60 + int(second) + int(milli) / 1000

    for block in blocks:
        lines = [line.strip() for line in block.splitlines() if line.strip()]
        if len(lines) < 2:
            continue
        index = 1 if re.match(r'^\d+$', lines[0]) else 0
        if index >= len(lines):
            continue
        match = pattern.search(lines[index])
        if not match:
            continue
        start = to_seconds(*match.groups()[0:4])
        end = to_seconds(*match.groups()[4:8])
        text = ' '.join(lines[index + 1:])
        text = re.sub(r'<[^>]+>', '', text).strip()
        text = re.sub(r'\s+', ' ', text)
        if text:
            segments.append({'start': round(start, 2), 'end': round(end, 2), 'text': text})
    return segments


def join_segments(segments):
    return '\n'.join(segment['text'] for segment in segments)


def try_subtitles(url, workdir):
    """先试平台自带字幕。返回 (segments, language) 或 (None, None)。"""
    try:
        import yt_dlp
    except ImportError:
        log('yt-dlp 不可用')
        return None, None

    options = {
        'skip_download': True,
        'writesubtitles': True,
        'writeautomaticsub': True,
        'subtitleslangs': SUBTITLE_LANGS,
        'subtitlesformat': 'srt/best',
        'outtmpl': os.path.join(workdir, 'sub_%(id)s'),
        'quiet': True,
        'no_warnings': True,
        'noprogress': True,
    }
    try:
        with yt_dlp.YoutubeDL(options) as ydl:
            ydl.download([url])
    except Exception as error:  # 字幕失败不算致命，后面还有转写兜底
        log('字幕获取失败：' + str(error))
        return None, None

    candidates = []
    for name in os.listdir(workdir):
        if not name.lower().endswith(('.srt', '.vtt')):
            continue
        path = os.path.join(workdir, name)
        for lang in SUBTITLE_LANGS:
            if f'.{lang}.' in name:
                candidates.append((SUBTITLE_LANGS.index(lang), lang, path))
                break
        else:
            candidates.append((99, 'unknown', path))
    if not candidates:
        return None, None

    candidates.sort(key=lambda item: item[0])
    for _, lang, path in candidates:
        segments = parse_srt(path) if path.lower().endswith('.srt') else []
        if segments:
            return segments, lang
    return None, None


def download_audio(url, workdir):
    import yt_dlp

    options = {
        'format': 'bestaudio/best',
        'outtmpl': os.path.join(workdir, 'audio.%(ext)s'),
        'quiet': True,
        'no_warnings': True,
        'noprogress': True,
    }
    with yt_dlp.YoutubeDL(options) as ydl:
        info = ydl.extract_info(url, download=True)
    for name in os.listdir(workdir):
        if name.startswith('audio.'):
            return os.path.join(workdir, name), info
    raise RuntimeError('音频下载完成但找不到文件')


def transcribe_file(audio_path, language, title_hint=''):
    from faster_whisper import WhisperModel

    if not os.path.isdir(MODEL_DIR):
        raise RuntimeError(f'找不到本地 whisper 模型：{MODEL_DIR}')

    log('加载模型...')
    model = WhisperModel(MODEL_DIR, device='cpu', compute_type='int8', cpu_threads=4)
    lang = None if language in (None, '', 'auto') else language
    log('开始转写...')
    segments_iter, info = model.transcribe(
        audio_path,
        language=lang,
        beam_size=5,
        vad_filter=True,
        condition_on_previous_text=False,
        no_speech_threshold=0.6,
    )
    segments = []
    for segment in segments_iter:
        text = segment.text.strip()
        if text:
            segments.append({'start': round(segment.start, 2), 'end': round(segment.end, 2), 'text': text})
    return segments, info


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--job', help='JSON 任务文件（优先于其它参数），含 input/mode/language/out/maxChars')
    parser.add_argument('--input')
    parser.add_argument('--mode', default=None, choices=['auto', 'subtitle', 'transcribe'])
    parser.add_argument('--language', default=None)
    parser.add_argument('--out')
    parser.add_argument('--max-chars', type=int, default=None)
    parser.add_argument('--keep-audio', action='store_true')
    parsed = parser.parse_args()

    if parsed.job:
        with open(parsed.job, 'r', encoding='utf-8') as handle:
            job = json.load(handle)
        args = argparse.Namespace(
            input=job.get('input'),
            mode=job.get('mode') or 'auto',
            language=job.get('language') or 'zh',
            out=job.get('out'),
            max_chars=int(job.get('maxChars') or 20000),
            keep_audio=False,
        )
    else:
        args = argparse.Namespace(
            input=parsed.input,
            mode=parsed.mode or 'auto',
            language=parsed.language or 'zh',
            out=parsed.out,
            max_chars=parsed.max_chars or 20000,
            keep_audio=parsed.keep_audio,
        )

    if not args.input:
        raise SystemExit('缺少 input')
    if not args.out:
        raise SystemExit('缺少 out')

    started = time.time()
    workdir = tempfile.mkdtemp(prefix='rd-video-')
    result = {'ok': False, 'source': None, 'input': args.input}
    audio_file = None

    try:
        segments = None
        language = None
        title = ''
        duration = None

        if os.path.isfile(args.input):
            # 本地视频/音频文件：直接转写，不经过 yt-dlp
            segments, asr_info = transcribe_file(args.input, args.language)
            language = asr_info.language
            duration = asr_info.duration
            result['source'] = 'asr'
            result['model'] = 'small'
        else:
            if args.mode in ('auto', 'subtitle'):
                segments, language = try_subtitles(args.input, workdir)
                if segments:
                    result['source'] = 'subtitle'

            if not segments and args.mode in ('auto', 'transcribe'):
                log('没有可用字幕，改为下载音频并转写')
                audio_file, info = download_audio(args.input, workdir)
                title = info.get('title') or ''
                duration = info.get('duration')
                segments, asr_info = transcribe_file(audio_file, args.language, title)
                language = asr_info.language
                duration = duration or asr_info.duration
                result['source'] = 'asr'
                result['model'] = 'small'

        if not segments:
            raise RuntimeError('既没有拿到字幕，也没有转写出内容')

        text = join_segments(segments)
        truncated = len(text) > args.max_chars
        result.update({
            'ok': True,
            'title': title,
            'language': language,
            'duration': round(duration, 1) if duration else None,
            'segments': segments,
            'segmentCount': len(segments),
            'text': text[:args.max_chars],
            'chars': len(text),
            'truncated': truncated,
            'elapsed': round(time.time() - started, 1),
        })
    except Exception as error:
        result['error'] = str(error)
        log('失败：' + str(error))
    finally:
        if audio_file and not args.keep_audio:
            try:
                os.remove(audio_file)
            except OSError:
                pass
        if not args.keep_audio:
            shutil.rmtree(workdir, ignore_errors=True)

    with open(args.out, 'w', encoding='utf-8') as handle:
        json.dump(result, handle, ensure_ascii=False, indent=2)
    print('WROTE ' + args.out)


if __name__ == '__main__':
    main()
