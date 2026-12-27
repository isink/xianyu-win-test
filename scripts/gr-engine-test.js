// 出货树 pyodide 公式引擎验证（云机用）：参数 = grist-app 目录。
// 复刻 sandbox/pyodide/pipe.js 的初始化与 loadCode 挂载方式，加载出货树内
// 全部 pyodide 包，再在 pyodide 里跑引擎自带 test_functions 单元测试。
// 用法: node gr-engine-test.js <grist-app 目录>
const path = require("path");
const fs = require("fs");
const APP_DIR = process.argv[2];
if (!APP_DIR) { console.error("missing app dir arg"); process.exit(2); }
const PYODIDE_DIR = path.join(APP_DIR, "sandbox", "pyodide");
const { loadPyodide } = require(path.join(PYODIDE_DIR, "worker", "node_modules", "pyodide"));
const { listLibs } = require(path.join(PYODIDE_DIR, "packages"));

async function copyFiles(pyodide, srcDir, tmpDir, destDir) {
  const root = fs.realpathSync(srcDir);
  await pyodide.FS.mkdir(tmpDir);
  await pyodide.FS.mount(pyodide.FS.filesystems.NODEFS, { root }, tmpDir);
  await pyodide.runPython(`
import os, shutil
def copytree(src, dst):
  os.makedirs(dst, exist_ok=True)
  for item in os.listdir(src):
    s = os.path.join(src, item)
    d = os.path.join(dst, item)
    if os.path.isdir(s):
      copytree(s, d)
    else:
      shutil.copy2(s, d)
copytree('${tmpDir}', '${destDir}')`);
  await pyodide.FS.unmount(tmpDir);
  await pyodide.FS.rmdir(tmpDir);
}

(async () => {
  const cacheDir = path.join(PYODIDE_DIR, "_build", "cache");
  fs.mkdirSync(cacheDir, { recursive: true });
  const pyodide = await loadPyodide({
    packageCacheDir: fs.realpathSync(cacheDir),
  });
  pyodide.setStderr({ batched: (d) => console.error("[py]", d) });

  const src = path.join(PYODIDE_DIR, "_build", "packages");
  const libs = (await listLibs(src)).available;
  console.log("packages available:", libs.length);
  const loaded = await pyodide.loadPackage(libs.map(i => i.fullName.replaceAll(path.sep, "/")), {
    messageCallback: () => {},
    errorCallback: (m) => console.error("[package error]", m),
  });
  console.log("packages loaded:", loaded.length);
  if (loaded.length !== libs.length) { throw new Error("package load mismatch"); }

  await copyFiles(pyodide, path.join(APP_DIR, "sandbox", "grist"), "/grist_src", "/grist");

  const out = await pyodide.runPythonAsync(`
import sys
sys.path.append('/')
sys.path.append('/grist')
import unittest
loader = unittest.TestLoader()
suite = loader.loadTestsFromName('test_functions')
runner = unittest.TextTestRunner(verbosity=0)
result = runner.run(suite)
print('tests run:', result.testsRun, 'failures:', len(result.failures), 'errors:', len(result.errors))
'ENGINE_TESTS_OK' if result.wasSuccessful() else 'ENGINE_TESTS_FAILED'
`);
  console.log("RESULT:", out);
  if (out !== "ENGINE_TESTS_OK") { process.exit(1); }
})().catch((e) => { console.error("ENGINE TEST ERROR:", e); process.exit(1); });
