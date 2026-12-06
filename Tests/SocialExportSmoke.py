#!/usr/bin/env python3
"""Disposable native social/web export qualification with original synthetic pixels.

FFmpeg is an external test decoder only. It is never installed, copied, linked or
included in the app. PLUGINCRAFT_TEST_CLI may select the matching trusted
PhotoCraft CLI used only to create colour-mode PSD fixtures. This script touches
its own profile, token and generated fixtures. An optional second argument retains the run in a selected empty folder.
"""

from contextlib import contextmanager
import hashlib
import hmac
import json
import os
from pathlib import Path
import secrets
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time
import zlib


class ExportSmoke:
    def __init__(self, executable, root):
        self.executable = Path(executable).resolve(strict=True)
        self.root = root.resolve()
        self.exchange = self.root / "Exchange"
        self.exchange.mkdir()
        self.output_root = self.exchange
        self.results = []
        self.ffmpeg = shutil.which("ffmpeg")
        if not self.ffmpeg:
            raise RuntimeError("This QA script needs an external FFmpeg decoder on the build machine; the shipped app does not.")
        self.cli = Path(os.environ.get("PLUGINCRAFT_TEST_CLI", self.executable.with_name("photocraft-cli"))).resolve()
        if not self.cli.is_file() or not os.access(self.cli, os.X_OK):
            raise RuntimeError("Set PLUGINCRAFT_TEST_CLI to a matching PhotoCraft CLI for colour-mode fixture generation.")
        self.token_file = self.root / "control.token"
        self.token = secrets.token_hex(32)
        with os.fdopen(os.open(self.token_file, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as handle:
            handle.write(self.token)
        with socket.socket() as reservation:
            reservation.bind(("127.0.0.1", 0))
            self.port = reservation.getsockname()[1]

    def call(self, method, params=None, *, expect_ok=True):
        with socket.create_connection(("127.0.0.1", self.port), timeout=120) as conn, conn.makefile("rwb") as wire:
            def request(name, arguments, good=True):
                wire.write(json.dumps({"id": name, "method": name, "params": arguments}).encode() + b"\n")
                wire.flush()
                line = wire.readline()
                assert line, f"Editor closed the control connection during {name}"
                reply = json.loads(line)
                assert reply["id"] == name and reply["ok"] == good, reply
                return reply["result"] if good else reply["error"]
            nonce = secrets.token_hex(32)
            challenge = request("auth.challenge", {"clientNonce": nonce})
            server_nonce = challenge["serverNonce"]
            def proof(role):
                message = f"photocraft-control-v1 {role}\n{nonce}\n{server_nonce}".encode()
                return hmac.new(self.token.encode(), message, hashlib.sha256).hexdigest()
            assert hmac.compare_digest(challenge["serverProof"], proof("server"))
            request("auth", {"proof": proof("client")})
            return request(method, params or {}, expect_ok)

    def command(self, name, params=None, *, expect_ok=True):
        return self.call("engine.execute", {"command": name, "params": params or {}}, expect_ok=expect_ok)

    def document(self):
        return self.call("ui.inspect")["document"]

    def record(self, name, **details):
        self.results.append({"name": name, "passed": True, **details})
        print(f"PASS {name}", flush=True)
        (self.root / "results.json").write_text(json.dumps(self.results, indent=2) + "\n")

    def fixture(self, name, width, height, pixel, *, depth=8):
        def chunk(kind, data):
            return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
        assert depth in (8,16)
        rows = b"".join(bytes([0]) + (bytes(channel for x in range(width) for channel in pixel(x, y)) if depth == 8
                                     else b"".join(struct.pack(">HHHH", *pixel(x,y)) for x in range(width))) for y in range(height))
        path = self.exchange / name
        path.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, depth, 6, 0, 0, 0))
                         + chunk(b"sRGB", b"\0") + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))
        return path

    def decode(self, name, width, height, *, depth=8):
        path = self.output_root / name
        run = subprocess.run([self.ffmpeg, "-nostdin", "-v", "error", "-i", str(path), "-frames:v", "1", "-f", "rawvideo",
                              "-pix_fmt", "rgba" if depth == 8 else "rgba64be", "pipe:1"], capture_output=True, timeout=40, check=True)
        assert len(run.stdout) == width * height * (4 if depth == 8 else 8), (name, len(run.stdout), width, height, run.stderr.decode(errors="replace"))
        return run.stdout

    def managed_sample(self, name, x, y):
        # FFmpeg verifies encoded samples. This independent system colour-management
        # path checks an opaque output that deliberately retains a wide-gamut profile.
        swift = r'''
import CoreGraphics
import Foundation
import ImageIO
let url = URL(fileURLWithPath: CommandLine.arguments[1])
guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
      let space = CGColorSpace(name: CGColorSpace.sRGB),
      let context = CGContext(data: nil, width: image.width, height: image.height,
                              bitsPerComponent: 8, bytesPerRow: image.width * 4,
                              space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
      let data = context.data else { fatalError("Could not colour-manage the generated fixture") }
context.setRenderingIntent(.relativeColorimetric)
context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
let x = Int(CommandLine.arguments[2])!, y = Int(CommandLine.arguments[3])!
precondition(x >= 0 && y >= 0 && x < image.width && y < image.height)
let pixels = data.assumingMemoryBound(to: UInt8.self), offset = (y * image.width + x) * 4
print([pixels[offset], pixels[offset+1], pixels[offset+2], pixels[offset+3]])
'''
        run = subprocess.run(["swift", "-e", swift, str(self.output_root / name), str(x), str(y)],
                             capture_output=True, text=True, timeout=45, check=True)
        return json.loads(run.stdout)

    def export(self, name=None, settings=None, *, preset=None, overwrite=None, good=True):
        before = self.document()
        session = self.call("ui.inspect")["session"]
        params = {"settings": settings or {}}
        if name is not None:
            params["path"] = name
        if preset is not None:
            params["preset"] = preset
        if overwrite is not None:
            params["overwrite"] = overwrite
        result = self.command("file.export.social", params, expect_ok=good)
        assert self.document() == before, ("Export changed the open document", before, self.document())
        assert self.call("ui.inspect")["session"] == session, "Export changed open documents or their selection"
        if good:
            assert result["bytes"] > 0 and result["width"] > 0 and result["height"] > 0, result
            assert isinstance(result["warnings"], list) and isinstance(result["targetMet"], bool), result
            if name is not None:
                path = self.output_root / name
                assert path.is_file() and path.stat().st_size == result["bytes"], (path, result)
                with path.open("rb") as encoded:
                    signature = encoded.read(12)
                signatures = {"png": signature.startswith(b"\x89PNG\r\n\x1a\n"),
                              "jpeg": signature.startswith(b"\xff\xd8"),
                              "webp": signature.startswith(b"RIFF") and signature[8:12] == b"WEBP"}
                assert signatures[result["format"]], ("File bytes disagree with the chosen format", name, result)
        return result

    @contextmanager
    def launch(self, *, read_root=None, write_root=None):
        read_root = self.exchange if read_root is None else Path(read_root)
        write_root = self.exchange if write_root is None else Path(write_root)
        self.output_root = write_root
        env = {k: v for k, v in os.environ.items() if not k.startswith(("PLUGINCRAFT_HOST_", "PHOTOCRAFT_CONTROL_TOKEN", "PHOTOCRAFT_CONFIG_DIR", "PLUGINCRAFT_SUPPORT_DIR"))}
        env.update(PHOTOCRAFT_CONFIG_DIR=str(self.root / "Settings"), PLUGINCRAFT_SUPPORT_DIR=str(self.root / "Support"))
        with (self.root / "editor.log").open("w") as log:
            process = subprocess.Popen([str(self.executable), "--new-instance", "--control", str(self.port), "--control-token-file", str(self.token_file),
                                        "--automation-read-root", str(read_root), "--automation-write-root", str(write_root)],
                                       env=env, stdout=log, stderr=subprocess.STDOUT)
        try:
            deadline = time.monotonic() + 45
            while True:
                assert process.poll() is None, "The isolated candidate exited; see editor.log"
                try:
                    self.call("ui.inspect")
                    break
                except ConnectionRefusedError:
                    assert time.monotonic() < deadline, "The isolated control server did not start"
                    time.sleep(0.1)
            yield
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
            self.token_file.unlink(missing_ok=True)

    def run(self):
        self.fixture("Source.png", 80, 40, lambda x, y: (32, 96, 160, 255))
        self.fixture("Neutral.png", 16, 12, lambda x, y: (128, 128, 128, 255))
        self.fixture("Detail.png", 128, 96, lambda x, y: (((x*73 ^ y*151) & 255), ((x*167 + y*61) & 255), ((x*31 ^ y*113) & 255), 255))
        precise = lambda x,y: (0x1234 + x*17, 0x7abc + (x+y)*37, 0xcdef - y*13, 65535)
        self.fixture("Fine16.png", 16, 12, precise, depth=16)
        precise_bytes = b"".join(struct.pack(">HHHH", *precise(x,y)) for y in range(12) for x in range(16))
        assert self.decode("Fine16.png",16,12,depth=16) == precise_bytes
        self.fixture("Alpha.png", 32, 24, lambda x, y: (240, 80, 40, 128) if x < 16 else ((240, 80, 40, (1, 2, 32, 64, 127, 129, 254, 255)[x-16]) if x < 24 else (77, 211, 33, 0)))
        modes = [("rgb",8),("rgb",16),("rgb",32),("grayscale",8),("grayscale",16),("grayscale",32),("cmyk",8),("cmyk",16),("lab",8),("lab",16)]
        fixture_env = {k: v for k, v in os.environ.items() if not k.startswith(("PLUGINCRAFT_HOST_", "PHOTOCRAFT_CONTROL_TOKEN", "PHOTOCRAFT_CONFIG_DIR", "PLUGINCRAFT_SUPPORT_DIR"))}
        fixture_env["PHOTOCRAFT_CONFIG_DIR"] = str(self.root / "FixtureSettings")
        for mode, depth in modes:
            operations = []
            if mode != "rgb":
                operations += ["--cmd", "image.mode." + mode, "--params", "{}"]
            if depth != 8:
                operations += ["--cmd", "image.mode.bits" + str(depth), "--params", "{}"]
            run = subprocess.run([str(self.cli), "run", str(self.exchange / "Neutral.png"), *operations, "--out", str(self.exchange / f"Mode-{mode}-{depth}.psd")],
                                 capture_output=True, text=True, env=fixture_env, timeout=45)
            assert run.returncode == 0, (mode, depth, run.stdout, run.stderr)
        special_modes = {
            "indexed": [("image.mode.indexedColor", {})],
            "bitmap": [("image.mode.grayscale", {}), ("image.mode.bitmap", {"method": "threshold"})],
            "duotone": [("image.mode.grayscale", {}), ("image.mode.duotone", {"type": "monotone", "inks": [{"name": "Synthetic magenta ink", "color": "#d02090"}]})],
            "multichannel": [("image.mode.multichannel", {})],
        }
        for mode, operations in special_modes.items():
            args = [str(self.cli), "run", str(self.exchange / "Neutral.png")]
            for command, params in operations:
                args += ["--cmd", command, "--params", json.dumps(params)]
            args += ["--out", str(self.exchange / f"Mode-{mode}.psd")]
            run = subprocess.run(args, capture_output=True, text=True, env=fixture_env, timeout=45)
            assert run.returncode == 0, (mode, run.stdout, run.stderr)
        p3 = subprocess.run([str(self.cli), "run", str(self.exchange / "Alpha.png"),
                             "--cmd", "edit.convertToProfile", "--params", '{"profile":"display-p3","intent":"relative"}',
                             "--out", str(self.exchange / "P3-alpha.psd")],
                            capture_output=True, text=True, env=fixture_env, timeout=45)
        assert p3.returncode == 0, (p3.stdout, p3.stderr)
        with self.launch():
            presets = self.command("file.export.socialPresets")
            if isinstance(presets, dict):
                presets = presets["presets"]
            ids = {preset["id"] for preset in presets}
            assert {"instagram-square", "instagram-portrait", "instagram-tall", "instagram-story", "facebook-square", "facebook-portrait", "facebook-story", "telegram-photo", "telegram-original", "web"} <= ids, presets
            self.record("Platform presets are available without an open document", presets=sorted(ids))
            self.command("file.export.social", {"settings": {}}, expect_ok=False)

            self.call("app.open", {"path": "Source.png"})
            base_layer = self.document()["activeLayer"]
            overlay = self.command("layer.new.layer", {"name": "Visible red half"})["layer"]
            self.command("select.rect", {"x": 0, "y": 0, "width": 40, "height": 40})
            self.command("edit.fill", {"contents": "color", "color": [224 / 255, 64 / 255, 32 / 255, 1]})
            self.command("select.deselect")
            expected = bytes(channel for y in range(40) for x in range(80) for channel in ((224, 64, 32, 255) if x < 40 else (32, 96, 160, 255)))
            self.command("layer.select", {"layer": base_layer})
            png = self.export("Composite.png", {"format": "png", "mode": "lossless"})
            assert (png["width"], png["height"]) == (80, 40), png
            assert self.decode("Composite.png", 80, 40) == expected
            webp = self.export("Composite.webp", {"format": "webp", "mode": "lossless"})
            assert self.decode("Composite.webp", webp["width"], webp["height"]) == expected
            self.record("PNG and WebP lossless export the full visible project instead of the selected layer", width=80, height=40)
            jpeg_composite = self.export("Composite.jpg", {"format": "jpeg", "mode": "optimized", "quality": 95})
            jpeg_rgba = self.decode("Composite.jpg", jpeg_composite["width"], jpeg_composite["height"])
            for x, colour in [(15, (224,64,32,255)), (65, (32,96,160,255))]:
                pixel = jpeg_rgba[(20*80+x)*4:(20*80+x)*4+4]
                assert max(abs(a-b) for a,b in zip(pixel, colour)) <= 4, ("JPEG obscured opaque project colours", list(pixel), colour)
            self.record("JPEG preserves opaque project content instead of covering it with its matte")

            group = self.command("layer.groupLayers", {"layer": overlay, "name": "Visible group"})["layer"]
            self.command("layer.select", {"layer": group})
            self.command("select.rect", {"x": 3, "y": 4, "width": 5, "height": 6})
            self.export("Selected-group.png", {"format": "png", "mode": "lossless"})
            assert self.decode("Selected-group.png", 80, 40) == expected
            self.command("select.deselect")
            self.command("select.deselectLayers")
            self.export("No-selected-layer.png", {"format": "png", "mode": "lossless"})
            assert self.decode("No-selected-layer.png", 80, 40) == expected
            self.record("Group selection, canvas selection and no selected layer preserve full-canvas export and editor state")

            fit = self.export("Fit.png", {"width": 40, "height": 40, "fit": "fit", "format": "png"})
            assert (fit["width"], fit["height"]) == (40, 20), fit
            crop = self.export("Crop.png", {"width": 40, "height": 40, "fit": "crop", "format": "png"})
            assert (crop["width"], crop["height"]) == (40, 40), crop
            cropped = self.decode("Crop.png", 40, 40)
            assert cropped[(20 * 40 + 5) * 4: (20 * 40 + 5) * 4 + 4] == bytes((224, 64, 32, 255))
            assert cropped[(20 * 40 + 35) * 4: (20 * 40 + 35) * 4 + 4] == bytes((32, 96, 160, 255))
            pad = self.export("Pad.png", {"width": 40, "height": 40, "fit": "pad", "format": "png", "transparency": True})
            assert (pad["width"], pad["height"]) == (40, 40), pad
            padded = self.decode("Pad.png", 40, 40)
            assert padded[3] == 0 and padded[((20 * 40 + 5) * 4) + 3] == 255, "Padding did not preserve transparent margins"
            natural = self.export("No-upscale.png", {"width": 800, "height": 400, "fit": "fit", "format": "png"})
            assert (natural["width"], natural["height"]) == (80, 40), natural
            enlarged = self.export("Explicit-upscale.png", {"width": 160, "height": 80, "fit": "fit", "format": "png", "allowUpscale": True})
            assert (enlarged["width"], enlarged["height"]) == (160, 80), enlarged
            self.record("Fit, centered crop and transparent padding retain geometry; enlargement requires explicit opt-in")

            opaque_webp = self.export("Opaque-resized.webp", {"format": "webp", "mode": "optimized", "width": 57, "height": 29})
            for name, width, height in [("Fit.png", fit["width"], fit["height"]),
                                        ("Explicit-upscale.png", enlarged["width"], enlarged["height"]),
                                        ("Opaque-resized.webp", opaque_webp["width"], opaque_webp["height"])]:
                pixels = self.decode(name, width, height)
                assert all(pixels[i] == 255 for i in range(3, len(pixels), 4)), "Resizing introduced a translucent canvas border"
            self.record("Opaque images keep opaque canvas borders after reduction and enlargement, including lossy WebP")

            analyzed = self.export(settings={"format": "png", "mode": "lossless"})
            assert analyzed["bytes"] == png["bytes"], (analyzed, png)
            target = self.export("Target.png", {"format": "png", "mode": "lossless", "maxBytes": 1})
            assert target["targetMet"] is False and target["warnings"], target
            reached = self.export("Target-met.jpg", {"format": "jpeg", "mode": "optimized", "maxBytes": 100_000})
            assert reached["targetMet"] and reached["bytes"] <= 100_000, reached
            self.record("Analyze reports exact encoded bytes and byte targets distinguish met from impossible")

            before_files = {p.name for p in self.exchange.iterdir()}
            for bad in [{"width": 0}, {"width": 4_000_000_000, "height": 4_000_000_000}, {"quality": 101}, {"format": "bad"}, {"mode": "bad"}, {"matte": [0, 1]}, {"format": "jpeg", "mode": "lossless"}, {"format": "webp", "width": 20_000, "height": 1, "fit": "pad"}]:
                self.export("Invalid.png", bad, good=False)
            self.export("Wrong-extension.jpg", {"format": "png"}, good=False)
            assert {p.name for p in self.exchange.iterdir()} == before_files
            self.export("Retry.png", {"format": "png", "mode": "lossless"})
            assert self.decode("Retry.png", 80, 40) == expected
            self.record("Invalid options write no files and the next valid export succeeds")

            self.command("file.close", {"save": "discard"})
            self.call("app.open", {"path": "Alpha.png"})
            alpha_png = self.export("Alpha-lossless.png", {"format": "png", "mode": "lossless"})
            prepared_rgba = self.decode("Alpha-lossless.png", alpha_png["width"], alpha_png["height"])
            alpha = self.export("Alpha-lossless.webp", {"format": "webp", "mode": "lossless"})
            rgba = self.decode("Alpha-lossless.webp", alpha["width"], alpha["height"])
            assert rgba == prepared_rgba, "Lossless WebP changed prepared PNG RGBA at alpha edges"
            left = rgba[(12 * 32 + 8) * 4: (12 * 32 + 8) * 4 + 4]
            right = rgba[(12 * 32 + 24) * 4: (12 * 32 + 24) * 4 + 4]
            assert max(abs(a-b) for a,b in zip(left, (240,80,40,128))) <= 1, left
            assert right[3] == 0, right
            jpeg = self.export("Alpha-matte.jpg", {"format": "jpeg", "mode": "optimized", "quality": 95, "matte": [255,255,255]})
            rgba = self.decode("Alpha-matte.jpg", jpeg["width"], jpeg["height"])
            left = rgba[(12 * 32 + 6) * 4: (12 * 32 + 6) * 4 + 4]
            right = rgba[(12 * 32 + 26) * 4: (12 * 32 + 26) * 4 + 4]
            assert max(abs(a-b) for a,b in zip(left, (247,167,147,255))) <= 5, left
            assert max(abs(a-b) for a,b in zip(right, (255,255,255,255))) <= 3, right
            self.record("WebP preserves alpha and JPEG composites against the selected matte without dark fringes")
            png_matte = self.export("Alpha-matte.png", {"format": "png", "mode": "lossless", "transparency": False, "matte": [255,255,255]})
            png_rgba = self.decode("Alpha-matte.png", png_matte["width"], png_matte["height"])
            left = png_rgba[(12*32+6)*4:(12*32+6)*4+4]
            assert max(abs(a-b) for a,b in zip(left, (247,167,147,255))) <= 2, ("PNG matte covered or changed visible image", list(left))
            assert all(png_rgba[i] == 255 for i in range(3,len(png_rgba),4)), "Transparency-off PNG still contains alpha"
            self.record("PNG transparency-off composites its matte behind the image")
            self.command("file.close", {"save": "discard"})

            self.call("app.open", {"path": "P3-alpha.psd"})
            for format, extension, tolerance in [("png", "png", 2), ("jpeg", "jpg", 5)]:
                name = f"P3-coloured-matte.{extension}"
                self.export(name, {"format": format, "mode": "lossless" if format == "png" else "optimized",
                                   "quality": 95, "transparency": False, "matte": [128,64,32],
                                   "convertToSrgb": False, "embedProfile": True})
                sample = self.managed_sample(name, 28, 12)
                assert max(abs(a-b) for a,b in zip(sample, (128,64,32,255))) <= tolerance, ("The retained P3 profile changed the selected sRGB matte", sample)
            self.command("file.close", {"save": "discard"})
            self.record("Preserved Display P3 exports display the selected coloured matte correctly in an independent ICC-aware decoder")

            self.call("app.open", {"path": "Detail.png"})
            maximum = self.export("Detail-maximum.jpg", {"format": "jpeg", "quality": 95})
            minimum = self.export("Detail-minimum.jpg", {"format": "jpeg", "quality": 40})
            assert maximum["bytes"] > minimum["bytes"], (maximum, minimum)
            target = (maximum["bytes"] + minimum["bytes"]) // 2
            adjusted = self.export("Detail-target.jpg", {"format": "jpeg", "quality": 95, "maxBytes": target})
            assert adjusted["targetMet"] and adjusted["bytes"] <= target and 40 <= adjusted["quality"] < 95, adjusted
            self.export("Detail-effective.jpg", {"format": "jpeg", "quality": adjusted["quality"]})
            assert (self.exchange / "Detail-effective.jpg").read_bytes() == (self.exchange / "Detail-target.jpg").read_bytes(), "Effective quality metadata does not reproduce the exported JPEG"
            self.record("Byte-budget search reports its effective quality and writes the exact JPEG that quality produces", effectiveQuality=adjusted["quality"], bytes=adjusted["bytes"], target=target)
            for format, extension in [("jpeg", "jpg"), ("webp", "webp")]:
                lower = self.export(f"Lower-quality.{extension}", {"format": format, "quality": 20})
                upper = self.export(f"Upper-quality.{extension}", {"format": format, "quality": 30})
                assert lower["bytes"] < upper["bytes"], (lower, upper)
                budget = (lower["bytes"] + upper["bytes"]) // 2
                for maximum_quality in (30, 90):
                    adjusted = self.export(f"Lower-target-{maximum_quality}.{extension}",
                                           {"format": format, "quality": maximum_quality, "maxBytes": budget})
                    assert adjusted["targetMet"] and adjusted["bytes"] <= budget and adjusted["quality"] < maximum_quality, adjusted
            self.command("file.close", {"save": "discard"})
            self.record("JPEG and WebP size targets can lower quality below both the selected maximum and forty")

            for mode, depth in modes:
                self.call("app.open", {"path": f"Mode-{mode}-{depth}.psd"})
                name = f"Neutral-{mode}-{depth}.png"
                result = self.export(name, {"format": "png", "mode": "lossless", "convertToSrgb": True})
                if depth == 16:
                    assert (self.exchange / name).read_bytes()[24] == 16, "Lossless PNG reduced a 16-bit source to 8-bit"
                pixels = self.decode(name, result["width"], result["height"])
                sample = pixels[(6*16+8)*4:(6*16+8)*4+4]
                assert max(abs(c-128) for c in sample[:3]) <= 3 and sample[3] == 255, (mode, depth, list(sample), result)
                self.command("file.close", {"save": "discard"})
                self.record(f"Managed {mode} {depth}-bit export preserves neutral gray without double transfer", sample=list(sample))

            self.call("app.open", {"path": "Fine16.png"})
            fine = self.export("Fine16-export.png", {"format": "png", "mode": "lossless", "convertToSrgb": True})
            assert (fine["width"],fine["height"]) == (16,12)
            assert (self.exchange / "Fine16-export.png").read_bytes()[24] == 16
            assert self.decode("Fine16-export.png",16,12,depth=16) == precise_bytes, "Lossless preparation discarded the source's low 16-bit samples"
            self.command("file.close", {"save": "discard"})
            self.record("Lossless PNG retains the original 16-bit sample precision, including non-8-bit low bits")

            for mode in ("indexed", "bitmap", "duotone"):
                self.call("app.open", {"path": f"Mode-{mode}.psd"})
                result = self.export(f"Special-{mode}.png", {"format": "png", "mode": "lossless", "convertToSrgb": True})
                pixels = self.decode(f"Special-{mode}.png", result["width"], result["height"])
                sample = pixels[(6*16+8)*4:(6*16+8)*4+4]
                if mode == "indexed":
                    assert max(abs(c-128) for c in sample[:3]) <= 2 and sample[3] == 255, (mode, list(sample))
                elif mode == "bitmap":
                    assert sample[0] == sample[1] == sample[2] and sample[0] in (0,255) and sample[3] == 255, list(sample)
                else:
                    assert max(sample[:3])-min(sample[:3]) > 15 and sample[3] == 255, ("Duotone ink colour was lost", list(sample))
                self.command("file.close", {"save": "discard"})
                self.record(f"{mode.title()} export preserves the rendered palette, bitmap or ink appearance", sample=list(sample))
            self.call("app.open", {"path": "Mode-multichannel.psd"})
            refused = self.export("Multichannel.png", {"format": "png"}, good=False)
            assert "multichannel" in str(refused).lower(), refused
            assert not (self.exchange / "Multichannel.png").exists()
            self.command("file.close", {"save": "discard"})
            self.record("Unsupported Multichannel export is refused explicitly without changing or writing the source")

            self.call("app.open", {"path": "Source.png"})
            # macOS stops rendering wholly occluded windows. The hosted form's
            # preview needs the same visible window a person opens it from.
            self.call("ui.focus")
            original_state = self.document()
            files = {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in self.exchange.iterdir() if p.is_file()}
            opened = self.call("ui.menu.invoke", {"command": "file.export.social"})
            dialog = opened["dialog"]
            deadline = time.monotonic() + 45
            while True:
                state = self.call("ui.inspect")
                entry = next(d for d in state["dialogs"] if d["id"] == dialog)
                status = entry["fields"].get("previewStatus")
                if status == "ready":
                    break
                assert status != "error", entry
                assert time.monotonic() < deadline, ("Dialog preview did not complete", entry)
                time.sleep(0.1)
            assert entry["fields"]["byteCount"] > 0, entry
            for view in ("before", "after"):
                self.call("ui.dialog.set", {"dialog": dialog, "field": "view", "value": view})
                current = next(d for d in self.call("ui.inspect")["dialogs"] if d["id"] == dialog)
                assert current["fields"]["view"] == view, current
            self.call("ui.dialog.set", {"dialog": dialog, "field": "zoom", "value": "actual"})
            current = next(d for d in self.call("ui.inspect")["dialogs"] if d["id"] == dialog)
            assert current["fields"]["zoom"] == "actual", current
            self.call("ui.dialog.set", {"dialog": dialog, "field": "zoom", "value": "fit"})
            self.call("ui.dialog.set", {"dialog": dialog, "field": "quality", "value": 101}, expect_ok=False)
            self.call("ui.dialog.cancel", {"dialog": dialog})
            assert self.document() == original_state
            assert not self.call("ui.inspect")["dialogs"]
            assert files == {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in self.exchange.iterdir() if p.is_file()}
            self.record("Native export dialog prepares exact-size preview and Cancel preserves project and files")

            existing = self.fixture("Existing.png", 3, 2, lambda x, y: (12, 34, 56, 255))
            old = existing.read_bytes()
            self.export("Existing.png", {"format": "png"}, good=False)
            assert existing.read_bytes() == old
            self.export("Existing.png", {"format": "png"}, overwrite=True)
            assert existing.read_bytes().startswith(b"\x89PNG\r\n\x1a\n")
            original = (self.exchange / "Source.png").read_bytes()
            self.export("Source.png", {"format": "png"}, overwrite=True, good=False)
            assert (self.exchange / "Source.png").read_bytes() == original
            self.export(str(self.exchange / "Source.png"), {"format": "png"}, overwrite=True, good=False)
            hard_link = self.exchange / "Source-hardlink.png"
            os.link(self.exchange / "Source.png", hard_link)
            self.export("Source-hardlink.png", {"format": "png"}, overwrite=True, good=False)
            assert hard_link.read_bytes() == original
            self.call("app.open", {"path": "Neutral.png"})
            self.export("Source.png", {"format": "png"}, overwrite=True, good=False)
            assert (self.exchange / "Source.png").read_bytes() == original
            self.command("file.close", {"save": "discard"})
            outside = self.root / "Outside.png"
            self.export(str(outside), {"format": "png"}, good=False)
            assert not outside.exists()
            self.export("../Escaped.png", {"format": "png"}, good=False)
            assert not (self.root / "Escaped.png").exists()
            protected = self.root / "Outside-target.png"
            protected.write_bytes(original)
            link = self.exchange / "Escape-link.png"
            link.symlink_to(protected)
            self.export("Escape-link.png", {"format": "png"}, overwrite=True, good=False)
            assert protected.read_bytes() == original and link.is_symlink()
            outside_dir = self.root / "OutsideDirectory"
            outside_dir.mkdir()
            directory_link = self.exchange / "Outside-link"
            directory_link.symlink_to(outside_dir, target_is_directory=True)
            self.export("Outside-link/Escaped.png", {"format": "png"}, good=False)
            assert not (outside_dir / "Escaped.png").exists()
            self.record("Replacement is explicit, open sources and symlinks are protected, and automation write roots are enforced")

            self.command("file.close", {"save": "discard"})


        self.overlapping_roots()

    def overlapping_roots(self):
        root = self.root / "OverlappingRoots"
        root.mkdir()
        test = ExportSmoke(self.executable, root)
        source = test.fixture("Nested-source.png", 32, 24, lambda x, y: (64, 96, 160, 255))
        original = source.read_bytes()
        alias = root / "Nested-source-alias.png"
        os.link(source, alias)
        try:
            with test.launch(read_root=test.exchange, write_root=root):
                test.call("app.open", {"path": "Nested-source.png"})
                assert test.document()["path"] is None, "Overlapping grants must not acquire an implicit Save path"
                test.command("layer.new.layer", {"name": "Unsaved nested edit"})
                test.command("edit.fill", {"contents": "color", "color": [0.2, 0.4, 0.6, 1]})
                valid = test.export("Fresh-export.png", {"format": "png", "mode": "lossless"})
                assert (valid["width"], valid["height"]) == (32,24)
                for destination in ("Exchange/Nested-source.png", str(source), "Nested-source-alias.png", str(alias)):
                    test.export(destination, {"format": "png"}, overwrite=True, good=False)
                    assert source.read_bytes() == original and alias.read_bytes() == original
                test.command("file.close", {"save": "discard"})
        finally:
            test.token_file.unlink(missing_ok=True)
        self.record("Overlapping read/write grants allow new exports while protecting source origins and hard-link aliases without adding a Save path")


def main():
    if len(sys.argv) not in (2, 3):
        raise SystemExit("Usage: SocialExportSmoke.py /absolute/path/to/PhotoCraft [empty-log-directory]")
    if len(sys.argv) == 3:
        root = Path(sys.argv[2]).resolve()
        root.mkdir(parents=True, exist_ok=True)
        if any(root.iterdir()):
            raise SystemExit("The log directory must be empty so fixtures cannot replace existing files.")
    else:
        parent = Path(__file__).resolve().parents[1] / ".build"
        parent.mkdir(exist_ok=True)
        root = Path(tempfile.mkdtemp(prefix="social-export-smoke.", dir=parent))
    print(f"Logs and generated fixtures: {root}", flush=True)
    test = ExportSmoke(sys.argv[1], root)
    try:
        test.run()
    except BaseException:
        print(f"FAIL; inspect {root / 'editor.log'} and {root / 'results.json'}", file=sys.stderr, flush=True)
        raise
    finally:
        test.token_file.unlink(missing_ok=True)
    print(f"Social export qualification passed ({len(test.results)} checks).", flush=True)


if __name__ == "__main__":
    main()
