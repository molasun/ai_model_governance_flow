# evalhub-cli —— 給 Tekton / Job 用的 EvalHub CLI 執行映像
#
# 為什麼要自包：
#   Tekton step 的現成映像（ose-cli / rhtw-tools）都沒有 eval-hub-sdk，
#   而叢集沒有對外網路（HF Hub 的 warning 已證明）→ 不能在 step 裡 pip install。
#   解法：**建置時**把套件裝進映像，**執行時**完全離線，只跟 EvalHub 講話。
#
# 建置（在有網路的筆電上做，推到叢集能拉的 registry）：
#   podman build -t quay.io/<you>/evalhub-cli:1.0.7 .
#   podman push quay.io/<you>/evalhub-cli:1.0.7
#
# 完全離線建置（連建置機都沒外網時）：
#   1) pip download "eval-hub-sdk[cli]==1.0.7" -d wheels/ \
#        --platform manylinux2014_x86_64 --python-version 3.12 --only-binary=:all:
#   2) 把 COPY wheels / 與下面註解掉的那行取消註解，其餘保持
#
# 驗證：
#   podman run --rm quay.io/<you>/evalhub-cli:1.0.7 evalhub version   # 應為 1.0.7
#
# 注意：本映像不含 oc。Tekton 的 token 用 secretKeyRef 注入即可，
#       EvalHub 的 base_url 用 Route（憑證有效），避免叢集內 .svc 自簽憑證問題。

FROM registry.redhat.io/ubi9/python-312:latest

ARG SDK_VERSION=1.0.7

USER 0

# CLI 需要 curl 做健康檢查；python3 已在基底映像（解析 results JSON 用得到）
RUN pip install --no-cache-dir "eval-hub-sdk[cli]==${SDK_VERSION}" \
    && dnf install -y curl-minimal jq \
    && dnf clean all \
    && rm -rf /root/.cache/pip

# 離線版（把 wheels 一起 COPY 進來）
# COPY wheels/ /wheels/
# RUN pip install --no-cache-dir --no-index --find-links=/wheels "eval-hub-sdk[cli]==${SDK_VERSION}"

# Tekton 以隨機 UID 執行 → HOME 必須可寫，否則 CLI 寫不了 ~/.config/evalhub/config.yaml
ENV HOME=/tmp \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1

# 不要設 ENTRYPOINT：Tekton step 會自己決定要跑 shell 還是 evalhub
USER 1001
CMD ["evalhub", "version"]
