<p align="center"><img width="1200" height="800" alt="4953519D-FFBC-418F-9213-57B530AB878E" src="https://github.com/user-attachments/assets/e703a320-ca57-4a6e-bb2b-a1a99a8b88b2" />

# CaptionMate 🎬

<p align="center">
<img src="https://img.shields.io/badge/macOS-15.0+-blue?style=flat-square&logo=apple&logoColor=white">
<img src="https://img.shields.io/badge/Swift-6.0.3-orange?style=flat-square&logo=swift&logoColor=white">
<img src="https://img.shields.io/badge/SwiftUI-Latest-blue?style=flat-square&logo=swift&logoColor=white">
<img src="https://img.shields.io/badge/License-Apache%202.0-green?style=flat-square&logo=apache&logoColor=white">
</p>

## 📱 앱스토어
> **[App Store 링크](https://apps.apple.com/kr/app/%EC%BA%A1%EC%85%98-%EB%A9%94%EC%9D%B4%ED%8A%B8-captionmate-%EC%9E%90%EB%8F%99-%EC%9E%90%EB%A7%89-%EC%83%9D%EC%84%B1/id6753956825?mt=12)**

### 페르소나
> 매 영상마다 자막을 직접 치느라 업로드가 늦어지는 컨텐츠 크리에이터.

### ADS
> CaptionMate는 AI를 활용해 음성을 텍스트로 전사해 자막 파일 형식(SRT/FCPXML/WebVTT/JSON)으로 만들어, 자막 작업 시간을 획기적으로 줄여주는 앱 입니다.

### 개발 기간
> 2025.02.23 ~ 2025.10.14

<br>

## 주요기능 및 스크린샷

### 🎙️ 음성 인식 및 전사

- **기기 내 음성 인식**: 기본 모델은 Whisper입니다. Apple Silicon Mac에서는 **모델 관리**에서 [Cohere Transcribe 2 Nano](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano)의 [Symphonics 비공식 Core ML 변환본](https://huggingface.co/symphonics/cohere-transcribe-2.0-nano-CoreML)을 내려받아 직접 선택할 수도 있습니다. 약 952MB이며 한국어 등 14개 언어를 지원합니다. 설치 후에는 오프라인으로 전사합니다.
- **다양한 언어 지원**: 영어, 한국어 및 기타 다국어 지원
- **온디바이스 고속 처리**: 네트워크 없이 빠르고 안전하게 전사
- **단어 단위 타임스탬프**: 정확한 자막 동기화를 위한 세밀한 타임스탬프 제공
- **영어로 번역**: 번역을 지원하는 다국어 Whisper 모델에서 음성을 영문 자막으로 변환합니다.

<div align="center">

| 메인 인터페이스 | 모델 관리 | 전사 설정 |
|-------|-------|-------|
| <img src="https://github.com/user-attachments/assets/4e8589bc-1c8c-4331-920e-8f833303f829" alt="메인 인터페이스" width="250" height="400">| <img src="https://github.com/user-attachments/assets/c2f23ed3-6203-4fb0-9936-d3eb2549f19f" alt="모델 관리" width="250" height="400"> | <img src="https://github.com/user-attachments/assets/9ee00eb1-f480-4976-b99b-1e56108a3a55" alt="전사 설정" width="250" height="400"> |

</div>

### 🎬 자막 내보내기

- **다양한 자막 형식**: SRT, WebVTT, JSON, Final Cut Pro XML 지원
- **실시간 미리보기**: 전사 결과를 실시간으로 확인

<div align="center">

| 전사 결과 | 자막 내보내기 | 파이널 컷 프로 연동 |
|-------|-------|-------|
| <img src="https://github.com/user-attachments/assets/c16ea6f8-ceee-4f97-894e-ec3b36a3fa2a" alt="전사 결과" width="250" height="400">| <img src="https://github.com/user-attachments/assets/0ba88f70-f56b-4938-859c-274aaaaf0803" alt="자막 내보내기" width="250" height="400"> | <img src="https://github.com/user-attachments/assets/5699150e-39a7-4c83-9c42-f4c254a66b84" alt="파이널 컷 프로 연동" width="250" height="400"> |

</div>

### 프로젝트 시작과 편집

- `⌘O` 또는 드래그로 오디오나 동영상을 엽니다. 동영상을 전사하면 자막 옆이나 위에 원본 영상이 표시됩니다. 재생 막대의 **영상 미리보기**로 숨기거나 다시 볼 수 있습니다. 여러 파일을 선택한 뒤 일괄 전사를 시작하면 선택한 항목부터 순서대로 처리하고, 프로젝트를 하나씩 저장한 뒤 다음 파일로 넘어갑니다.
- `⌘O` 또는 드래그로 UTF-8 SRT·WebVTT 파일(최대 16MB)을 하나 열면 모델이나 원본 오디오 없이도 편집할 수 있습니다. 자막만 고르려면 `⇧⌘O`를 사용하세요.
- 전사할 파일을 연 뒤 설치된 모델이 없으면 추천 모델과 용량이 표시됩니다. **모델 다운로드**를 누르고 준비가 끝나면 **전사 시작**(`⌘Return`)을 누르세요. 다운로드 중에는 같은 자리에서 진행률을 확인하거나 취소할 수 있습니다. 다른 모델은 사이드바에서 선택할 수 있습니다.
- 첫 화면에 내 YouTube 영상 링크를 하나 끌어 놓거나 **YouTube 링크…**에서 붙여 넣으세요. Studio 열기를 눌러야 브라우저로 이동합니다. Studio에서 받은 영상은 전사하고 SRT·VTT는 바로 편집합니다. 링크만으로 영상을 다운로드하거나 전사하지는 않습니다.
- 고칠 문장을 클릭하면 바로 입력할 수 있습니다. 자막을 나누거나 합치고, 필요 없는 자막은 삭제하세요. `⌘Z`로 되돌릴 수 있습니다. 원음을 들으려면 문장 위의 재생 버튼을 누르세요.
- 한 문장만 잘못 들렸다면 원본과 모델이 준비된 상태에서 **이 구간 다시 전사**(`⌥⌘R`)를 누르세요. 현재 문장과 새 자막을 비교한 뒤 교체합니다. 시작·종료 시각과 화자는 바뀌지 않습니다. 직접 편집한 번역 줄도 교체되므로 두 줄을 모두 확인하세요.
- **이중 언어 자막**에서 Apple 번역을 사용하거나, 자막 개수와 시작·종료 시각이 일치하는 번역 SRT·VTT를 불러오세요. 언어를 처음 쓸 때는 macOS에서 다운로드를 요청할 수 있습니다. 미리 보고 적용하면 원문 아래에 번역이 추가됩니다. 두 줄은 함께 편집하고 `⌘Z` 한 번으로 적용을 취소할 수 있습니다. 바뀐 자막의 단어 시각은 제거됩니다.
- `⌥⌘P`로 재생하거나 일시 정지합니다. 편집 중 `⌥⌘←`·`⌥⌘→`로 이전·다음 자막으로 이동합니다. `⌥⌘L`로 구간 반복을 켜면 이동한 자막의 원음이 반복됩니다. `⌘F`로 찾기와 바꾸기를 열고 `Esc`로 닫습니다. `⌘G`로 다음 결과 이동, `⌥⌘↑`·`⌥⌘↓`로 검수 항목을 이동합니다.
- 내보내기 창에서 시간 오류나 긴 자막 경고 옆의 구간 번호를 누르면 저장하지 않고 해당 자막으로 돌아갑니다. 시간 오류는 고쳐야 하며, 경고만 있으면 그대로 저장할 수 있습니다.
- **교정 사전**에서 **정확히 일치**는 대소문자까지 같은 문자열을 바꿉니다. **용어**는 ‘Open AI’로 ‘openai’나 ‘OPEN  AI’도 찾아 바꾸되 다른 단어의 일부는 건드리지 않습니다. ‘캡션 메이트’를 ‘CaptionMate’로 등록하면 ‘캡션메이트는’이 ‘CaptionMate는’이 됩니다. 규칙은 이 Mac에 저장되며, 바뀔 자막을 확인한 뒤 현재 문서에 적용하거나 한 번에 되돌릴 수 있습니다.
- 빠른 수정은 현재 필터 또는 전체 자막을 대상으로 하며, 적용 전후와 삭제될 단어 시각을 표시합니다.
- **편집 완료**는 읽기 화면으로 돌아갑니다. 프로젝트 저장은 `⌘S`, 내보내기는 `⇧⌘E`입니다. 저장하지 않은 작업은 프로젝트 폴더의 `Recovery`에 임시 보관되며, 다시 열 때 원본을 덮어쓰지 않고 복사본으로 복구할 수 있습니다.

### 화자 분리와 자막 검수

- **모델 관리**에서 화자 분리 모델을 다운로드하면 이 Mac에서 화자를 구분할 수 있습니다. 화자 수는 기본적으로 자동 감지하며 직접 지정한 인원수는 다음 분석에 적용됩니다.
- 단어 시각이 원문과 맞으면 실제 발화 구간을 기준으로 화자를 배정합니다. 동점이면 미배정으로 남깁니다. 여러 사람이 동시에 말할 때는 화자 수와 배정이 달라질 수 있으므로 원음을 들어 보세요.
- 읽기 화면에서도 미배정·화자 혼합 후보를 확인하고, 검수 목록에서 해당 자막으로 이동하거나 원음 구간을 재생할 수 있습니다. 후보 표시는 정확도 점수가 아닙니다.
- 화자별 대표 구간을 듣고 이름을 지정할 수 있습니다. 재분석은 수동 보정이 있으면 교체 전에 확인하며, 이전 배정 복원과 Undo/Redo를 지원합니다.
- 단어 시각과 음성 분석 경계가 일치하는 경우 `화자 전환 지점에서 분할`을 사용할 수 있습니다. 시각 정보가 없는 기존 파일은 화자 분리를 켜고 다시 전사해야 합니다.
- **내보내기**(`⇧⌘E`)는 편집한 자막 전체를 바로 저장합니다. 저장 창에서 형식을 선택하세요. 줄 길이와 화자 표시는 **추가 옵션**에서 조정하고, 결과를 먼저 보고 싶을 때만 미리보기를 여세요. 취소하면 형식과 설정이 바뀌지 않습니다.
- Final Cut Pro가 설치되어 있으면 FCPXML 저장 시 **추가 옵션 → 내보낸 뒤 Final Cut Pro에서 열기**를 선택할 수 있습니다. 해당 내보내기에만 적용됩니다. FCPXML은 선택한 프레임 속도에 맞춰 자막 시작과 끝을 가장 가까운 프레임에 놓습니다.
- 단어별 자막이 필요하면 Whisper 전사 전에 고급 설정에서 **단어 단위 타임스탬프**를 켜세요. Nano 또는 화자 분리 사용 시에는 자동으로 계산합니다. SRT·WebVTT·FCPXML에서 단어 시각이 없거나 편집한 내용과 맞지 않는 자막은 문장으로 유지됩니다.
- `개인정보 및 저장 공간`에서 로컬 처리 방식, 프로젝트 폴더와 삭제 방법을 확인할 수 있습니다. 프로젝트 삭제는 원본 녹음이나 내보낸 자막·복구 파일을 삭제하지 않습니다.


### ⚙️ 고급 설정 및 보안

- **모델 선택**: 속도와 정확도에 따라 선택하거나 이미 설치한 모델을 사용합니다. 모델을 내려받기 전에 용량을 확인할 수 있습니다.
- **성능 최적화**: Neural Engine, CPU, GPU 연산 유닛 설정과 prewarming 기능으로 성능 최적화
- **기본·고급 설정 분리**: 자주 쓰는 옵션을 먼저 표시하고 온도·작업자 수·토큰 한도 등은 접힌 고급 설정에 배치
- **다국어 지원**: 영어, 한국어 언어 설정 지원
- **다크모드 지원**: 다크모드 지원
- **보안**: 모든 전사는 온디바이스로 처리됩니다. 파일/텍스트는 서버로 전송되지 않습니다.

<div align="center">

| 다크 모드 | 다국어 지원 | 고급 설정 |
|-------|-------|-------|
| <img src="https://github.com/user-attachments/assets/5ff7a473-e12c-45b3-8046-754742df4efe" alt="다크 모드" width="250" height="400">| <img src="https://github.com/user-attachments/assets/95a0abb3-6b33-4c11-a637-ec966df0cadd" alt="다국어 지원" width="250" height="400"> | <img src="https://github.com/user-attachments/assets/9ee00eb1-f480-4976-b99b-1e56108a3a55" alt="고급 설정" width="250" height="400"> |

</div>

</div>

## 🚀 빠른 시작

### 개발 환경 설정
새로운 개발자를 위한 상세한 설정 가이드는 [SETUP.md](SETUP.md)를 참고하세요.

### 필수 요구사항
- **macOS**: 15.0 이상
- **Xcode**: 16.0 이상
- **Swift**: 6.0.3 이상
- **Homebrew**: 패키지 관리자
- **Mint**: Swift 패키지 관리자

### 자동 설정 (권장)
```bash
git clone https://github.com/cho407/CaptionMate.git
cd CaptionMate
./scripts/setup.sh
open CaptionMate/CaptionMate.xcodeproj
```

### 수동 설정
```bash
git clone https://github.com/cho407/CaptionMate.git
cd CaptionMate
brew install mint
mint bootstrap
open CaptionMate/CaptionMate.xcodeproj
```

## 🛠️ 기술 스택

### 개발 환경
<img src="https://img.shields.io/badge/Xcode-147EFB?style=flat-square&logo=Xcode&logoColor=white"> <img src="https://img.shields.io/badge/v16.2-147EFB?style=flat-square">
<img src="https://img.shields.io/badge/macOS-15.0-blue?style=flat-square&logo=apple&logoColor=white">

### 사용 기술
<img src="https://img.shields.io/badge/Swift-F05138?style=flat-square&logo=Swift&logoColor=white"> <img src="https://img.shields.io/badge/v6.0.3-F05138?style=flat-square">
<img src="https://img.shields.io/badge/SwiftUI-0d42a0?style=flat-square&logo=swift&logoColor=white">
<img src="https://img.shields.io/badge/Combine-FF6B6B?style=flat-square&logo=swift&logoColor=white">

### 주요 라이브러리 및 프레임워크
<img src="https://img.shields.io/badge/WhisperKit-000000?style=flat-square&logo=openai&logoColor=white">
<img src="https://img.shields.io/badge/Core%20ML-FF6B6B?style=flat-square&logo=apple&logoColor=white">
<img src="https://img.shields.io/badge/AVFoundation-FF6B6B?style=flat-square&logo=apple&logoColor=white">
<img src="https://img.shields.io/badge/UniformTypeIdentifiers-FF6B6B?style=flat-square&logo=apple&logoColor=white">

> Powered by [WhisperKit](https://github.com/argmaxinc/WhisperKit) and [OpenAI Whisper](https://github.com/openai/whisper).

### 개발 도구
<img src="https://img.shields.io/badge/SwiftFormat-000000?style=flat-square&logo=swift&logoColor=white">
<img src="https://img.shields.io/badge/GitHub%20Actions-2088FF?style=flat-square&logo=github-actions&logoColor=white">
<img src="https://img.shields.io/badge/Mint-000000?style=flat-square&logo=swift&logoColor=white">

<br>

## 🏗️ 시스템 아키텍처

### MVVM 패턴
CaptionMate는 **MVVM (Model-View-ViewModel)** 아키텍처를 기반으로 구축되었습니다:

- **Model**: 데이터 모델 및 비즈니스 로직
- **View**: SwiftUI 기반 사용자 인터페이스
- **ViewModel**: 뷰와 모델 간의 데이터 바인딩 및 상태 관리

### 핵심 컴포넌트
- **ContentViewModel**: 메인 전사 로직 및 상태 관리
- **AudioViews**: 오디오 재생 및 파형 시각화
- **TranscriptionViews**: 전사 설정 및 결과 표시
- **ModelManagementViews**: AI 모델 관리 인터페이스

### 사용자 플로우 (User Flow)
<p align="center">
<img width="800" alt="CaptionMate User Flow" src="https://github.com/user-attachments/assets/46d4c513-70de-4836-a48a-1c6b4977152a">
</p>

### 엔티티 관계도 (ERD)
<p align="center">
<img width="800" alt="CaptionMate ERD" src="https://github.com/user-attachments/assets/58322566-82af-4e99-9aee-ab749a5eb981">
</p>

## 👥 개발자

<div align="center">
<table style="font-weight : bold">
<tr>
<td align="center">
<a href="https://github.com/cho407">
<img alt="조형구 (Harrison Cho)" src="https://avatars.githubusercontent.com/cho407" width="80" />
</a>
</td>
</tr>
<tr>
<td align="center">조형구 (Harrison Cho)</td>
</tr>
<tr>
<td align="center">
<strong>Lead Developer</strong><br>
iOS/macOS 개발자
</td>
</tr>
</table>
</div>

## 📞 문의 및 지원

- **이메일**: parfume407@gmail.com
- **GitHub Issues**: [버그 리포트 및 기능 요청](https://github.com/cho407/CaptionMate/issues)
- **Wiki**: [프로젝트 위키](https://github.com/cho407/CaptionMate/wiki)

## 📄 라이센스

CaptionMate는 **Apache License 2.0**에 따라 배포됩니다. 자세한 내용은 [LICENSE](https://github.com/cho407/CaptionMate/blob/main/LICENSE) 파일을 참조하세요.

---

<p align="center">
<strong>🎬 CaptionMate로 더 쉽고 빠른 자막 제작을 경험해보세요!</strong>
</p>
