# PyInstaller spec — 网页更新监控工作台服务端（onedir）
# 构建：pyinstaller monitor-svc.spec --noconfirm（产物 dist/monitor-svc/）
import os
import sys

sys.path.insert(0, os.path.join(os.getcwd(), "src"))

from PyInstaller.utils.hooks import collect_all, collect_data_files, collect_submodules

hiddenimports = []
datas = []
binaries = []

hiddenimports += collect_submodules("changedetectionio")
# importlib.resources 以字符串引用的资源包，静态分析抓不到，显式声明
hiddenimports += ["changedetectionio.content_fetchers.res"]
datas += collect_data_files("changedetectionio")
# API 蓝图按相对路径读包外 docs/api-spec.yaml（主路径 ../../docs 与回退 ../docs 都给一份）
datas += [
    (os.path.join(os.getcwd(), "src", "docs", "api-spec.yaml"), "docs"),
    (os.path.join(os.getcwd(), "src", "docs", "api-spec.yaml"), "changedetectionio/docs"),
    # 占位：api 是纯代码包、冻结后磁盘上没有该目录，而 api/__init__.py 用
    # dirname(__file__)/../docs 拼路径，中间目录不存在时内核解析直接 ENOENT。
    (os.path.join(os.getcwd(), "src", "docs", "api-spec.yaml"), "changedetectionio/api"),
]
print(f"[spec] changedetectionio submodules: {len(hiddenimports)}, data files: {len(datas)}")

for pkg in ("apprise", "flask_babel", "inscriptis", "extruct", "socketio", "engineio",
            "timeago", "babel", "dateparser", "dateparser_data",
            "openapi_core", "openapi_spec_validator", "openapi_schema_validator",
            "jsonschema", "jsonschema_specifications", "prance", "rdflib"):
    try:
        d, b, h = collect_all(pkg)
        datas += d
        binaries += b
        hiddenimports += h
    except Exception as e:
        print(f"collect_all({pkg}) skipped: {e}")

a = Analysis(
    ["build-entry.py"],
    pathex=["src"],
    binaries=binaries,
    datas=datas,
    hiddenimports=hiddenimports,
    hookspath=[],
    hooksconfig={},
    runtime_hooks=[],
    excludes=[
        "litellm",
        "selenium",
        "pyppeteer",
        "pyppeteerstealth",
        "playwright",
        "pytest",
        "pytest_flask",
        "pytest_mock",
        "gevent",
        "tkinter",
        "matplotlib",
        "numpy.tests",
        "changedetectionio.tests",
    ],
    noarchive=False,
)

pyz = PYZ(a.pure)

exe = EXE(
    pyz,
    a.scripts,
    [],
    exclude_binaries=True,
    name="monitor-svc",
    debug=False,
    bootloader_ignore_signals=False,
    strip=False,
    upx=False,
    console=True,
)

coll = COLLECT(
    exe,
    a.binaries,
    a.datas,
    strip=False,
    upx=False,
    name="monitor-svc",
)
