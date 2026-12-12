# CROWN CONNECT - MP913i BLE 연결 확인용 시작 프로젝트

이 프로젝트는 MP913i 장치를 검색하고 연결한 뒤 BLE 서비스/특성 UUID와 속성(Read/Write/Notify)을 표시하는 **읽기 전용 진단용 시작 코드**입니다.

차량 잠금/해제, 트렁크, 시동 등 제어 명령은 포함하지 않습니다. UUID가 보인다는 사실만으로 명령 형식이나 인증 절차가 확인된 것은 아닙니다.

## Windows에서 iPhone 테스트 IPA 만들기(클라우드 빌드)

1. GitHub 무료 계정을 만들고 이 프로젝트를 새 저장소(repository)에 업로드합니다.
2. 저장소의 `Actions` 탭을 엽니다.
3. `Build CROWN CONNECT iOS test IPA` 워크플로를 선택하고 `Run workflow`를 누릅니다.
4. 빌드가 완료되면 아래 `Artifacts`에서 `crown-connect-unsigned-ipa`를 내려받습니다.
5. IPA는 서명되지 않은 테스트 파일입니다. Windows의 Sideloadly 등으로 개인 Apple 계정으로 서명·설치해야 합니다.

GitHub Actions의 macOS 빌드 시간은 공개 저장소의 표준 GitHub-hosted runner에서 무료로 제공되는 조건을 활용합니다. 저장소에 비밀번호, Apple 계정 정보, 인증서 또는 개인 자료를 올리지 마세요.

## Windows 설치 도구

Sideloadly 공식 사이트: https://sideloadly.io/

무료 Apple 계정으로 서명한 앱은 일반적으로 7일마다 다시 설치/갱신해야 합니다. Apple의 무료 Personal Team 제한이 적용됩니다.

## 기술적 제한

- Windows 자체에서는 Xcode/iOS 빌드를 실행할 수 없습니다. 이 프로젝트는 GitHub Actions의 macOS runner를 이용해 빌드합니다.
- iOS BLE 권한 문구는 빌드 과정에서 추가됩니다.
- 이 버전은 BLE 검색·연결·서비스/특성 확인용이며 차량 제어 명령은 포함하지 않습니다.
- MP913i의 FFE0/FFE9/FFE4/F202 UUID 정보만으로 제어 프로토콜, 인증, 암호화 방식은 알 수 없습니다. 제조사 문서 또는 정상 동작하는 앱의 합법적인 진단 자료를 통해 확인해야 합니다.
