<p align="center">
  <img src="AppIcon_1024.png" width="160" alt="WinOnMac Logo" />
</p>

<h1 align="center">WinOnMac</h1>

<p align="center">
  <b>Run Windows 11 on Apple Silicon Mac with Zero-Touch Setup & Built-in Ultra-Light Debloater</b><br/>
  <i>페러럴즈처럼 쉽고, 100% 무료 오픈소스(Apple Hypervisor.framework + QEMU)로 작동하는 맥용 Windows 11 매니저</i>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Platform-macOS_14%2B_(Apple_Silicon)-blue?style=for-the-badge&logo=apple" />
  <img src="https://img.shields.io/badge/Engine-Apple_HVF_%2B_QEMU-green?style=for-the-badge" />
  <img src="https://img.shields.io/badge/License-MIT-orange?style=for-the-badge" />
</p>

---

## ✨ Why WinOnMac? (기존 무료 VM들과 무엇이 다른가요?)

맥에서 무료로 Windows 11을 설치하려다 포기하는 가장 큰 이유 5가지를 **100% 전자동(Zero-Touch)**으로 해결했습니다:

1. **No More TPM / SecureBoot / RAM Errors (`autounattend.xml` 자동 주입)**
   - Windows 11 설치 시 마주치는 *"이 PC에서는 Windows 11을 실행할 수 없습니다"* 오류와 macOS HVF의 `tpm-tis-device` 커널 충돌(`HV_BAD_ARGUMENT`)을 무인 응답 파일 자동 주입으로 완벽히 우회합니다.
2. **No More Stuck in UEFI `Shell>` (`startup.nsh` 자동 부팅)**
   - `Press any key to boot from CD or DVD...` 타이밍을 놓쳐도 검은색 `Shell>` 화면에 갇히지 않고 스스로 Windows 설치 미디어를 찾아 부팅합니다.
3. **Zero-Touch Network & High-Res Display Drivers (`NetKVM` & `viogpu` 자동 내장)**
   - 설치 후 인터넷이 안 되거나 해상도가 `800x600`에 고정되는 문제를 해결하기 위해, GitHub 고속 CDN에서 드라이버 ISO를 자동 다운로드하고 설치 단계에서 기가비트 랜카드 및 고해상도 GPU 드라이버를 자동 주입합니다.
4. **Built-in Windows 11 Diet & Turbo Optimizer (초경량 윈도우 다이어트 툴 탑재)**
   - 맥에서 돌아가는 가상머신에 불필요한 **30여 종의 기본 앱(뉴스, 날씨, 계산기, Xbox, 솔리테어, 코파일럿, 클립챔프 등) 일괄 삭제**, **창 애니메이션/투명 아크릴 효과 제거(폰트 가독성 ClearType은 유지)**, **백그라운드 텔레메트리/인덱싱 서비스 중지**를 원클릭으로 수행해 4GB RAM에서도 날아다니게 만듭니다.
5. **Pre-Flight 8-Point Health Check & Guest-to-Host Screen Controller**
   - 부팅 전 8대 장애 요인(VVFAT 500MB 초과, 64MB NVRAM 규격, 포트 충돌, 호스트 메모리 보호 등)을 사전 진단 및 자동 복구하며, 윈도우 내부 리모컨과 맥 메뉴바 아이콘으로 언제든 전체화면과 100% 창 모드를 오갈 수 있습니다.

---

## 🚀 Quick Start (설치 및 사용 방법)

### 1. 다운로드 및 실행
1. [Releases](../../releases) 페이지에서 **`WinOnMac.dmg`**를 다운로드하여 `Applications` 폴더로 드래그합니다.
2. 앱 실행 후 상단 **하이퍼바이저 엔진 상태**에서 QEMU가 설치되어 있지 않다면 **`[⚡ 엔진 1분 자동 설치]`** 버튼을 누릅니다 (Homebrew 기반 자동 설치).

### 2. Windows 11 설치 (3-Step Assistant)
1. 앱 내 **`[MS 공식 ISO 다운로드]`** 링크를 눌러 Windows 11 ARM64 ISO를 받은 뒤 **`[ISO 파일 선택...]`**으로 연결합니다.
2. 우측 상단 **`[▶ Windows 시작]`** 버튼만 누르면 디스크 생성, 64MB UEFI/NVRAM 프로비저닝, 드라이버 다운로드, TPM 우회 및 부팅이 한 번에 진행됩니다.
3. 설치 완료 후 Windows 내 공유 드라이브(`QEMU VVFAT`)에 있는 **`1_Click_Install_Network_And_Display.bat`** 또는 **`2_Click_Windows_Diet_Turbo_Optimizer.bat`**을 실행하면 네트워크, 고해상도 화면, 윈도우 초경량 다이어트가 즉시 완료됩니다!

---

## 🛠 Build from Source

```bash
git clone https://github.com/jeun013/WinOnMac.git
cd WinOnMac
./build_app.sh
open WinOnMac.app
```

---

## 📄 License
MIT License
