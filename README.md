# SSH over OTG for (d)ArkOS

v1.1

This script enables SSH/SFTP access to your (d)ArkOS device via USB OTG connection.<br>
本脚本通过 USB OTG 连接为 (d)ArkOS 设备提供 SSH/SFTP 访问。

It configures a USB gadget that creates a network interface and provides DHCP service for automatic IP assignment to connected devices.<br>
脚本配置 USB gadget 以创建网络接口，并通过 DHCP 服务为接入设备自动分配 IP 地址。

## Features

- Creates USB RNDIS/ECM network gadget<br>创建 USB RNDIS / ECM 网络 gadget
- Assigns static IP to device (192.168.7.1)<br>为设备分配静态 IP 192.168.7.1
- Provides DHCP service to connected clients (range: 192.168.7.100-200)<br>为接入客户端提供 DHCP 服务（地址段 192.168.7.100-200）
- Starts SSH service for remote access<br>启动 SSH 服务以支持远程访问
- Supports gamepad controls via gptokeyb<br>通过 gptokeyb 支持手柄操作

## Usage

Place this script in /opt/system/Tools or /roms/ports and run it on your device.<br>
将脚本置于 /opt/system/Tools 或 /roms/ports，在设备上执行。

Startup takes a few seconds. Once the dialog appears, the OTG link is ready: Yes tears the network down on exit, No leaves it running. No is the default.<br>
等待数秒，对话框出现后即可通过 OTG 连接；选择 Yes 在退出时拆除网络，选择 No 保留运行，默认选项为 No。

The gadget, DHCP and SSH service keep running after the script exits. Run it again to stop them, or pass `stop`:<br>
脚本退出后 gadget、DHCP 与 SSH 服务继续运行。再次执行脚本或传入 `stop` 参数可将其停止：

```bash
"/opt/system/Tools/SSH over OTG for ArkOS.sh" stop
```

## Credits

Based on work by AlternativeRoom4499<br>
基于 AlternativeRoom4499 的工作改写

https://www.reddit.com/r/R36S/comments/1kzwn5d/ssh_over_otg_on_arkos_installed_r36sc/
