# 网页更新监控工作台 — 服务端入口（PyInstaller 冻结用）
# 与上游 changedetection.py 等价，多一步 freeze_support 以便冻结后
# multiprocessing 的 spawn 子进程能正确回到本入口。
import multiprocessing

multiprocessing.freeze_support()

import changedetectionio

if __name__ == "__main__":
    changedetectionio.main()
