# 把本地面试 HTML 接入会听

每场面试可以从本机 HTML 或会听窗口开始、暂停、继续和停止。会听把应用播放声保存到 WAV 左声道，把处理回声后的麦克风保存到右声道，同步写入带北京时间的 Markdown。录音和识别都在 Mac 上完成。请先取得参与者同意。

## 试用两个虚构场次

在仓库根目录执行以下命令。首次打包会下载并校验离线模型和运行库。Apple 芯片使用下列命令，Intel 芯片可将 `--package-arm64` 换成 `--package`，产物在 `dist/universal/`。

```sh
./script/build_and_run.sh --package-arm64 --interview
open "dist/arm64/会听面试录音.app"
python3 script/interview_page.py examples/local-interview/slots.json --output "$TMPDIR/interviews.html"
open -a "Google Chrome" "$TMPDIR/interviews.html"
```

签名工具需要 Python 3.9 或更新版本。选一个尚未使用的输出文件名。同一份离线 HTML 可以单独移动和打开。

1. 在一场的卡片点「连接会听」。核对原生窗口显示的姓名、场次和配对码，点「允许此页控制」。网页每次重新载入或切换到另一场时需重新配对。
2. 点「开始录音」，按 macOS 提示授权麦克风与系统音频。如果 Chrome 提示本地网络权限，请允许。点「暂停」会结束当前 WAV，继续后新建分段。
3. 点「停止并保存」，从卡片回放 WAV 或打开 Markdown。试录可用「删除…」将本轮的文件一起移到废纸篓。
4. 浏览器无法访问回环端口时，在会听点「选择工作台 HTML…」导入同一文件，选中场次后用原生控件操作。也可以点卡片的「在会听中打开本场」。

会听按日期、稳定 ID、场次和录音轮次将结果放在 `~/Library/Application Support/会听面试/录音/`。同一场停止后再次开始会新建一轮。需要到点录音时，逐场点「预约自动录音」，提前完成系统权限设置，保持 Mac 登录且唤醒，并自行进入会议。自动录音到排期结束或录满 60 分钟时停止，取较早者。手动录音由使用者结束。

## 接入已有页面生成器

提供一个场次数组。每条记录含稳定的 `id`、显示名 `name`、带时区的 `start` 和 `end`。同名人员使用不同 ID。示例文件只包含虚构记录。生成器将时间统一为东八区，与会听的时间显示对齐。

- **直接生成整页**。用上面的命令将 `slots.json` 换成自己的本机文件。生成的页面包含全部按钮、样式和脚本。
- **嵌入现有卡片**。Python 生成器可以复用 `script/interview_page.py` 的 `signing_key()` 和 `card_for(slot, key)`，再将 `controls.js` 内联一次。其他语言也可以用 `python3 script/interview_page.py one-slot.json --ticket` 得到单场凭据，将它填入本目录的 `card.html`。渲染名字和属性时要进行 HTML 转义。保留双引号的 `data-rec-ticket="…"` 供原生导入。
- **只需原生操作**。在本地卡片放 `huiting-interview://select/<ticket>` 链接和上述 `data-rec-ticket` 属性。调用链接只选中场次，录制由使用者开始。

每台 Mac 首次生成时创建自己的 32 字节密钥，保存在 `~/Library/Application Support/会听面试/工作台密钥`，权限为 0600。凭据是原始 UTF-8 JSON 与其 HMAC-SHA256 各自做无填充 Base64URL 后用点连接。签名与生成均在录制用的 Mac 账户完成。提交模板或分享示例时使用未签名的虚构数据。

### 本机网页控制协议

范例使用 `POST http://127.0.0.1:17863/v1/desk`，发送 `Content-Type: application/json` 和 `X-Huiting-Desk: 1`。浏览器以磁盘文件打开页面时提供空来源（Origin 的值为 `null`）。程序同时校验本机 Host、场次签名及原生窗口批准的页面会话。页面只传动作与场次凭据，文件位置由程序生成。

| 操作 | 请求和结果 |
| --- | --- |
| 配对 | 发送 `{action:"pair", ticket, client}`，其中 `client` 为本页新生成的随机 UUID。两边显示 UUID 的末六位供核对。等待原生批准时定期请求 `status`，配对请求 90 秒过期。 |
| 查询 | `status` 返回本场状态、已保存文件、预约状态和当前 `revision`。切换场次时先处理原场正在进行的录音。 |
| 控制 | `start`、`pause`、`resume`、`stop`、`arm` 和 `disarm` 发送相同的 `ticket`、`client` 和最近一次返回的 `revision`。收到 HTTP 409 后先重新查询状态，由使用者决定下一步。 |
| 删除 | 经使用者确认，发送 `delete`、`revision` 和本场已结束录音返回的 `takeID`。 |
| 打开结果 | 使用 `files[].waves` 和 `files[].markdown` 返回的本机文件 URL。每轮录音的时间、状态和文件夹可从同一条记录获取。 |

## 核对录音和说话来源

用同意参加测试的两端先后说两句不同的话，到保存目录回放左右声道，再看文字稿时间及来源。「应用音频」可包含同一通话的多个远端声音。外放时，麦克风也可能收到对端说话。会听结合两轨在多个频段上的变化和波形延迟处理残余回声，将难以区分的原句和时间收在「待核片段（疑似串音）」。在窗口展开该组，或在 Markdown 文末查阅。做面试记录时，可按时间回听这些片段。

`swift test` 运行场次、录音状态、声道对齐和串音回归。需要检查真实离线模型时，指定 `HUITING_ASR_TEST_ASSETS` 为已打包 App 的 `Contents`，`HUITING_ASR_TEST_WAVS` 为带中英文合成样例的目录。用合成样例的测试与实际设备通话分别核对。
