# CROWN CONNECT — ESP32 펌웨어

차량 리모컨 키의 [잠금]/[해제] 버튼을 릴레이로 대신 눌러 주는 블루투스 장치 펌웨어입니다.

## 준비물
- ESP32 개발보드 (USB 포트 있는 것)
- 2채널 릴레이 모듈(5V)
- 여분 리모컨 키 (배터리 끼운 상태로 사용)
- 차량 USB 충전기(상시 전원)

## 배선
| ESP32 | 연결 대상 |
|---|---|
| 5V | 릴레이 VCC |
| GND | 릴레이 GND |
| D26 | 릴레이 IN1 (잠금) |
| D27 | 릴레이 IN2 (해제) |

- 릴레이 **CH1 의 COM·NO** → 리모컨 **잠금 버튼** 두 접점에 납땜
- 릴레이 **CH2 의 COM·NO** → 리모컨 **해제 버튼** 두 접점에 납땜
- 리모컨은 **자기 배터리를 끼운 그대로** 둡니다.

## 꼭 바꿀 것
`crown_connect_esp32.ino` 맨 위의
```
static const char* SECRET = "change-this-secret-0000";
```
이 비밀 문구를 본인만 아는 값으로 바꾸세요. **아이폰 앱에도 똑같이** 넣어야 합니다.

릴레이가 반대로 동작하면(명령 없이도 눌림) `RELAY_ACTIVE_LOW` 를 `false` 로 바꾸세요.

## 보드에 올리는 방법 (PC에서 1회)
1. Arduino IDE 설치: https://www.arduino.cc/en/software
2. 파일 → 기본 설정 → 추가 보드 매니저 URL 에 아래 주소 추가
   `https://raw.githubusercontent.com/espressif/arduino-esp32/gh-pages/package_esp32_index.json`
3. 툴 → 보드 → 보드 매니저 에서 **esp32** 검색 후 설치
4. 이 폴더의 `crown_connect_esp32.ino` 를 엽니다.
5. ESP32 를 USB 로 연결하고, 툴 → 보드에서 **ESP32 Dev Module**, 포트를 선택
6. 업로드(→) 버튼을 누릅니다.

> 참고: GitHub Actions 의 **Build ESP32 firmware** 는 코드가 정상 컴파일되는지만 검사합니다.
> 실제 보드 설치는 위 Arduino IDE 로 PC에서 해야 합니다.

## 동작
- 아이폰이 연결되면 장치가 난수를 보내고, 앱이 비밀 문구로 증명합니다(인증).
- 인증된 폰만 잠금/해제를 보낼 수 있습니다.
- 인증된 폰이 멀어져 연결이 끊기면 자동으로 잠급니다.
