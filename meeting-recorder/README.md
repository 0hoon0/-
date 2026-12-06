# 회의록 · iPhone 업무용 녹음

iOS 17 이상에서 실행하는 SwiftUI 앱입니다. 아이폰에 M4A 녹음을 저장하면서 짧은 음성 구간을 분석 서버로 보냅니다. 인식되는 원문은 스트리밍으로 표시하고, 구간이 완료되면 화자 표시와 번역을 추가합니다. 회의를 마치면 화자별 기록, 핵심 요약, 할 일, 전체 번역과 일정 후보를 확인할 수 있습니다.

- 녹음을 시작한 뒤 화면을 잠가도 iOS 백그라운드 오디오 세션으로 녹음합니다. 실시간 현황이 켜져 있으면 잠금 화면에서 경과 시간을 확인하고 **일시정지**, **녹음 재개**, **녹음 종료**를 누를 수 있습니다. 통화나 오디오 입력 변경이 감지되면 현재 녹음을 저장합니다.
- 제목을 비워 두면 분석 서버가 대화 내용을 바탕으로 제목을 작성합니다. 이 제목은 앱의 회의 목록과 M4A 공유 파일, Google Drive에 반영됩니다.
- 알림을 허용하면 새 일정 후보의 제목과 시간이 아이폰 알림에 표시됩니다. 알림에서 **예**를 선택하면 기본 Google Calendar에 저장합니다. **아니오**를 선택하면 해당 알림을 닫습니다. 회의 상세 화면에서도 같은 일정을 등록할 수 있습니다.
- Google Drive를 연결하고 자동 저장을 켜면 녹음을 `회의 녹음/연도-월/`에 업로드합니다. 분석 서버가 연결된 경우 제목 분석을 먼저 시도합니다. iOS가 백그라운드 작업을 중단하면 앱을 다시 열 때 분석과 업로드를 재시도합니다.
- 인터넷 없이도 녹음과 재생을 할 수 있습니다. 분석 서버가 연결되면 회의 상세 화면에서 분석을 다시 시작할 수 있습니다. 실시간 자막의 지연과 화자 라벨 정확도는 발화 길이, 네트워크, 서버 응답에 따라 달라집니다. 짧거나 겹치는 발화는 실시간 화자 라벨이 달라질 수 있습니다.
- 약 24MB 이상인 녹음 파일은 서버에서 구간으로 나누어 화자를 분리합니다. 이 경우 구간마다 화자 라벨을 독립적으로 매깁니다. 서버는 최대 128MiB 파일을 받습니다.

## 아이폰에 설치

Mac에 Xcode를 설치하면 포함된 `ios/MeetingRecorder.xcodeproj`를 바로 열 수 있습니다. 아래 명령으로 시뮬레이터용 빌드를 실행할 수 있습니다. 저장소의 GitHub Actions에도 같은 빌드가 등록되어 있습니다. 시뮬레이터 산출물은 Mac의 시뮬레이터에서 확인하는 용도입니다.

```bash
./scripts/ios.sh build
```

처음 한 번은 Xcode에 Apple 계정으로 로그인하고 아이폰을 Mac에 연결한 뒤, 아이폰에서 Mac을 신뢰하고 개발자 모드를 켭니다. Xcode의 **Devices and Simulators**에서 아이폰의 **Identifier**를 확인합니다. Apple 팀 ID와 고유한 Bundle Identifier를 지정하면 아래 명령이 개발용 서명 설정, 빌드, 기기 설치와 앱 실행을 수행합니다.

```bash
APPLE_TEAM_ID=YOUR_TEAM_ID DEVICE_UDID=YOUR_IPHONE_IDENTIFIER \
BUNDLE_ID=com.yourcompany.meetingrecorder ./scripts/ios.sh install
```

또는 Xcode에서 **MeetingRecorder**와 **RecordingActivityWidget** 두 타깃의 **Signing & Capabilities**에 같은 Apple 팀을 선택하고 아이폰 대상으로 **Run**을 실행합니다. Bundle Identifier를 바꿀 때는 프로젝트 수준의 `RECORDER_BUNDLE_ID`를 수정해 두 타깃의 ID를 함께 맞추세요. 업무용 배포나 TestFlight에는 해당 Apple 개발자 계정과 배포 서명이 필요합니다.

### Google Calendar와 Drive 연결

Google Cloud 프로젝트에서 **Google Calendar API**와 **Google Drive API**를 사용 설정합니다. OAuth 동의 화면을 구성하고, 테스트 모드라면 로그인할 계정을 테스트 사용자로 추가합니다. 앱의 Bundle Identifier와 일치하는 **iOS OAuth 클라이언트**를 만든 뒤 Xcode의 타깃 Build Settings에서 `GOOGLE_CLIENT_ID`에 클라이언트 ID를, `GOOGLE_REVERSED_CLIENT_ID`에 역순 클라이언트 ID를 입력합니다. 예를 들어 ID가 `123-example.apps.googleusercontent.com`이면 역순 ID는 `com.googleusercontent.apps.123-example`입니다. 설치 명령에 `GOOGLE_CLIENT_ID`를 함께 지정하면 역순 ID를 자동으로 설정합니다. 아이폰에서 앱을 다시 실행하고 설정에서 두 서비스를 연결합니다. 기본 캘린더에 대한 일정 권한과 앱이 생성한 Drive 파일에 대한 권한을 각각 요청합니다.

## 분석 서버

Node.js 22 이상과 FFmpeg를 설치합니다. `OPENAI_API_KEY`와 32바이트 이상의 무작위 `RECORDER_TOKEN`을 호스팅 서비스의 비밀 설정에 넣습니다. 키는 서버에만 두고, 아이폰의 앱 설정에는 HTTPS 서버 주소와 연결 토큰만 입력합니다. 분석 서버에서 `api.openai.com`으로 HTTPS 연결할 수 있어야 합니다.

```bash
cd meeting-recorder
./scripts/server.sh
curl -fsS http://127.0.0.1:3100/health
```

`.env.example`을 `.env`로 복사해 로컬 실행값을 설정할 수 있습니다. 연결 후 앱의 **설정 → 저장 및 연결 확인**으로 토큰과 화자 분리 모델 접근을 검사하세요. API 키는 분석 서버에, 연결 토큰은 분석 서버와 아이폰 앱에 저장합니다. 아이폰에서 접근 가능한 HTTPS 주소가 있어야 기존 녹음을 분석할 수 있습니다. 기본 서버는 `127.0.0.1:3100`에서만 수신합니다. 호스팅 환경에서는 HTTPS 프록시 뒤에 두고 필요할 경우 `HOST=0.0.0.0`과 `PORT`를 지정합니다. 서버를 공개 인터페이스에 바인딩할 때 토큰이 필요합니다. 프록시 본문 제한은 최대 파일 크기(128MiB), 요청 시간 제한은 긴 녹음의 처리 시간에 맞춥니다. 앱을 분석 서버에 연결하면 업무 음성이 분석을 위해 서버 및 OpenAI API로 전송됩니다. 실사용 전에 대상 데이터의 외부 전송이 조직 정책에 맞는지 확인합니다.

## 실제 기기에서 확인할 항목

1. 녹음을 시작해 아이폰을 30초 이상 잠급니다. 잠금 화면에 실시간 현황이 보이면 경과 시간을 확인하고 **녹음 종료**를 누릅니다. 잠금 해제 후 저장된 녹음을 재생해 잠금 중 발화까지 들어 있는지 확인합니다. 실시간 현황이 안 보이면 아이폰 설정의 **앱 → 회의록 → 실시간 현황**을 확인하세요.
2. 두 사람이 시간과 날짜가 명확한 외국어 회의를 녹음합니다. 녹음 중 자막과 번역, 종료 후 화자 라벨과 요약, 일정 후보를 확인합니다.
3. 후보 하나를 승인하고 기본 캘린더에 정확한 날짜와 시간으로 등록됐는지 확인합니다. Drive 자동 저장을 켜고 새 녹음이 월별 폴더에 들어가는지 확인합니다.
4. 비행기 모드에서 잠금 녹음을 확인합니다. 연결 복구 후 기존 파일을 분석하고, Drive 업로드가 재시도되는지 확인합니다.

## TestFlight 자동 배포

저장소는 iPhone용 arm64 빌드를 GitHub Actions에서 검증합니다. 이때 생성하는 unsigned 빌드는 배포에 앞서 기기용 바이너리를 확인하는 용도입니다.

실제 설치용 TestFlight 빌드를 만들려면 Apple Developer Program 팀에서 앱의 Bundle ID를 등록하고, 같은 ID로 App Store Connect 앱 레코드를 한 번 생성합니다. GitHub 저장소에 `meeting-recorder-testflight` 환경을 만들고 배포 가능 태그와 승인자를 설정합니다. 아래 항목은 이 환경의 **Secrets** 또는 **Variables**에 저장합니다.

| 종류 | 이름 | 값 |
| --- | --- | --- |
| Secret | `IOS_DISTRIBUTION_P12_B64` | Apple Distribution 인증서와 개인키를 담은 .p12를 Base64로 인코딩한 값 |
| Secret | `IOS_DISTRIBUTION_P12_PASSWORD` | .p12 암호 |
| Secret | `IOS_APPSTORE_PROFILE_B64` | 이 앱의 App Store Connect 프로비저닝 프로파일을 Base64로 인코딩한 값 |
| Secret | `IOS_WIDGET_APPSTORE_PROFILE_B64` | 앱 Bundle ID에 `.RecordingActivityWidget`을 붙인 위젯의 App Store Connect 프로파일을 Base64로 인코딩한 값 |
| Secret | `ASC_API_KEY_P8_B64` | App Store Connect 팀 API 키 .p8을 Base64로 인코딩한 값 |
| Variable | `ASC_API_KEY_ID` | API 키 ID |
| Variable | `ASC_ISSUER_ID` | API 키 발급자 ID |
| Variable | `GOOGLE_CLIENT_ID` | Google 연결이 필요한 경우, 같은 Bundle ID로 만든 iOS OAuth 클라이언트 ID |

설정이 준비된 후 배포할 커밋에 `meeting-recorder-testflight-vX.Y.Z` 태그를 푸시하면 GitHub Actions가 해당 버전으로 서명하고 App Store Connect에 업로드합니다. 업로드 후 처리된 빌드를 App Store Connect의 TestFlight 내부 테스터 그룹에 추가하면 초대받은 사용자가 아이폰의 TestFlight 앱에서 설치할 수 있습니다. 실제 녹음은 아이폰에서 위 확인 절차대로 검증합니다.
