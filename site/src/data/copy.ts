// 랜딩페이지 카피와 기능 투어 문구.
import { providers } from './providers';
import { site } from './site';

const brand = site.brand;

export const copy = {

  'nav-label': '주요 탐색',
  'nav-github': 'GitHub',

  'hero-title': 'AI 사용량을 한눈에 확인하세요.',
  'hero-download': '다운로드',
  'hero-features': '기능 둘러보기',
  'hero-requirements': 'macOS 15 이상 · Apple Silicon 및 Intel',
  'hero-languages': '한국어 · English · 日本語',

  'providers-label': '지원 AI 서비스',
  'features-label': '주요 기능',

  'join-description': 'AI에 붙여넣으면 기능 추가부터 버그 수정, PR 생성까지 진행합니다.',
  'join-copy': 'Contribute with ai: copy prompt',
  'join-copy-short': 'Contribute: prompt',
  'join-copy-hint': '클릭하여 프롬프트 복사',
  'join-copied': '복사했습니다',
  'join-copy-failed': '복사하지 못했습니다. 아래 문장을 직접 복사해 주세요.',


  'closing-heading': 'AI 사용량을 한 번에 확인하세요!',
  // 설명은 두 문장을 각각 한 줄로 표시.
  'closing-description-lead': '남은 한도부터 비용, 토큰, 초기화 예측까지.',
  'closing-description-body': '여러 서비스와 계정을 메뉴 막대 한곳에서 확인하세요.',
  // appcast에서 최신 정식 버전을 읽으면 {version}을 v1.0.0 형식으로 채움. 못 읽으면 closing-releases 유지.
  'closing-releases': 'GitHub 릴리즈',
  'closing-release-version': '{version} 릴리즈',

  'footer-copyright': '© 2026 kimchanhyung98',
  'footer-provider-notice': 'All AI service names and logos are trademarks of their respective owners.',
  // 포크 고지는 문장 안에 링크가 들어가 Footer.astro가 직접 씀.

  'meta-title': `${brand} — Mac에서 한눈에 보는 AI 사용량`,
  'meta-desc': `${providers.length}개 AI 서비스의 사용량, 비용, 여러 계정과 Codex 초기화 예측을 Mac 메뉴 막대에서 확인. 한국어·영어·일본어를 지원하는 무료 오픈소스 앱.`,

  '404-h': '여기에는 아무것도 없습니다.',
  '404-link': '첫 페이지로',
} as const;

export interface Tab {
  id: 'menu-bar' | 'dashboard' | 'statistics' | 'reset-watch' | 'soft-limit' | 'accounts';
  name: string;
  description: [string, string];
  /** 그래픽의 접근성 이름. 내용은 읽히므로 무엇인지만 요약. */
  visualLabel: string;
  note?: string;
}

export const tabs: Tab[] = [
  {
    id: 'menu-bar',
    name: '메뉴 막대',
    description: ['작업 중에도 AI 사용량을', '바로 확인하세요.'],
    visualLabel: '맥북의 메뉴 막대로 확대해 AI 사용량을 확인하는 예시',
  },
  {
    id: 'dashboard',
    name: '대시보드',
    description: ['사용량과 초기화 시간을', '서비스별로 확인하세요.'],
    visualLabel: '메뉴 막대를 클릭해 사용량 대시보드를 여는 예시',
  },
  {
    id: 'statistics',
    name: '사용량 통계',
    description: ['비용과 토큰 사용량을', '기간별로 확인하세요.'],
    visualLabel: '같은 대시보드 상단의 비용·토큰 사용량 통계 강조',
    note: '오늘·어제·30일 통계와 백만 토큰당 비용 비교. iCloud로 여러 Mac의 사용 이력 합산.',
  },
  {
    id: 'reset-watch',
    name: '초기화 예측',
    description: ['Codex·Antigravity 초기화 예측과', '사용 가능한 리셋을 한눈에.'],
    visualLabel: 'Codex Reset Watch의 예측 확률·커뮤니티 투표율과 남은 초기화권 개수 예시',
    note: 'Reset Watch는 비공식 공개 예측. 개인 한도 초기화를 보장하지 않으며, 새 예측 알림은 설정에서 선택.',
  },
  {
    id: 'soft-limit',
    name: '한도 안내선',
    description: ['내가 정한 사용 한도를', '막대 안 안내선으로 확인하세요.'],
    visualLabel: '주간 사용량 막대의 90% Soft Limit 안내선 예시',
    note: '베타 업데이트를 켠 뒤 실험실에서 주간·월간 구독 한도의 안내선을 1–100%로 설정. 현재 자동 작업 취소는 지원하지 않음.',
  },
  {
    id: 'accounts',
    name: '계정',
    description: ['여러 계정을 등록하고', '필요한 계정으로 전환하세요.'],
    visualLabel: '설정의 빈 계정 목록에 Account 1을 추가하는 예시',
    note: 'Claude·Codex 계정을 한 카드 또는 개별 카드로 표시. 대시보드의 계정 선택은 조회용이며, 실제 전환은 설정이나 우클릭 메뉴에서 확인 후 실행.',
  },
];
