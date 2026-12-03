#!/usr/bin/env python3
"""Generate and upload static index.html directory listings for an R2 bucket."""

import argparse
import html
import json
import subprocess
import tempfile
import urllib.parse


def format_size(size: int) -> str:
    if size < 1024:
        return f"{size} B"
    val = float(size)
    for unit in ("KB", "MB", "GB", "TB"):
        val /= 1024.0
        if val < 1024.0 or unit == "TB":
            if val >= 100:
                return f"{val:.0f} {unit}"
            if val >= 10:
                return f"{val:.1f} {unit}"
            return f"{val:.2f} {unit}"
    return f"{size} B"


def list_prefix(bucket: str, endpoint: str, prefix: str):
    dirs = set()
    files = []
    token = None
    while True:
        cmd = [
            "aws", "s3api", "list-objects-v2",
            "--bucket", bucket,
            "--endpoint-url", endpoint,
            "--delimiter", "/",
            "--output", "json",
        ]
        if prefix:
            cmd += ["--prefix", prefix]
        if token:
            cmd += ["--continuation-token", token]
        raw = subprocess.check_output(cmd).decode("utf-8")
        data = json.loads(raw) if raw.strip() else {}
        for cp in data.get("CommonPrefixes") or []:
            p = cp.get("Prefix", "")
            if p:
                dirs.add(p)
        for obj in data.get("Contents") or []:
            key = obj.get("Key", "")
            if not key or key == prefix or key == f"{prefix}index.html":
                continue
            files.append((key, int(obj.get("Size", 0)), str(obj.get("LastModified", "-"))))
        if data.get("IsTruncated"):
            token = data.get("NextContinuationToken")
        else:
            break
    return sorted(dirs), sorted(files, key=lambda x: x[0])


def render_html(prefix: str, dirs, files) -> str:
    display = "/" if not prefix else f"/{prefix}"
    title = f"Index of {display}"
    rows = []
    if prefix:
        rows.append(
            '<tr><td class="name"><a href="../">../</a></td><td class="size">-</td><td class="date">-</td></tr>'
        )
    for d in dirs:
        name = d[len(prefix):]
        href = urllib.parse.quote(name.rstrip("/")) + "/"
        rows.append(
            f'<tr><td class="name"><a href="{href}">{html.escape(name)}</a></td><td class="size">-</td><td class="date">-</td></tr>'
        )
    for key, size, modified in files:
        name = key[len(prefix):]
        href = urllib.parse.quote(name)
        mod_str = modified.replace("T", " ").split(".")[0].rstrip("Z").split("+")[0] + " UTC"
        rows.append(
            f'<tr><td class="name"><a href="{href}">{html.escape(name)}</a></td>'
            f'<td class="size">{format_size(size)}</td>'
            f'<td class="date">{html.escape(mod_str)}</td></tr>'
        )
    return (
        "<!DOCTYPE html>\n"
        '<html lang="en">\n<head>\n<meta charset="utf-8">\n'
        '<meta name="viewport" content="width=device-width, initial-scale=1">\n'
        f"<title>{html.escape(title)}</title>\n"
        "<style>\n"
        "  :root { color-scheme: light dark; }\n"
        "  body { font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace; max-width: 960px; margin: 2rem auto; padding: 0 1rem; line-height: 1.5; }\n"
        "  h1 { font-size: 1.25rem; margin-bottom: 1rem; word-break: break-all; }\n"
        "  table { width: 100%; border-collapse: collapse; }\n"
        "  th, td { text-align: left; padding: 0.35rem 0.6rem; border-bottom: 1px solid rgba(128,128,128,0.2); }\n"
        "  th { font-weight: 600; opacity: 0.75; }\n"
        "  td.size, th.size { text-align: right; white-space: nowrap; }\n"
        "  td.date, th.date { text-align: right; white-space: nowrap; opacity: 0.8; }\n"
        "  a { text-decoration: none; }\n"
        "  a:hover { text-decoration: underline; }\n"
        "</style>\n</head>\n<body>\n"
        f"<h1>{html.escape(title)}</h1>\n"
        "<table>\n<thead><tr><th>Name</th><th class=\"size\">Size</th><th class=\"date\">Last Modified</th></tr></thead>\n"
        "<tbody>\n" + "\n".join(rows) + "\n</tbody>\n</table>\n</body>\n</html>\n"
    )


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--bucket", required=True)
    parser.add_argument("--endpoint", required=True)
    parser.add_argument("prefixes", nargs="+")
    args = parser.parse_args()

    for raw_prefix in args.prefixes:
        prefix = "" if raw_prefix in ("", "/") else raw_prefix.lstrip("/")
        if prefix and not prefix.endswith("/"):
            prefix += "/"
        dirs, files = list_prefix(args.bucket, args.endpoint, prefix)
        body = render_html(prefix, dirs, files)
        with tempfile.NamedTemporaryFile("w", encoding="utf-8", suffix=".html") as tf:
            tf.write(body)
            tf.flush()
            subprocess.check_call([
                "aws", "s3", "cp", tf.name,
                f"s3://{args.bucket}/{prefix}index.html",
                "--endpoint-url", args.endpoint,
                "--content-type", "text/html; charset=utf-8",
                "--cache-control", "public, max-age=60",
            ])


if __name__ == "__main__":
    main()
