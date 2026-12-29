export interface Want { bundleName?: string; abilityName?: string; uri?: string; action?: string; parameters?: Record<string, Object>; }
export namespace AbilityConstant { interface LaunchParam { launchReason?: number } }
export namespace common {
  interface ApplicationInfo { name: string }
  interface ResourceManager { getStringSync(id: number, ...args: (string | number)[]): string }
  interface Context { filesDir: string; applicationInfo: ApplicationInfo; resourceManager: ResourceManager }
  interface ApplicationContext { setColorMode(mode: ConfigurationConstant.ColorMode): void }
  interface AbilityInfo { bundleName: string; name: string }
  interface UIAbilityContext extends Context { config: Configuration; abilityInfo: AbilityInfo; getApplicationContext(): ApplicationContext }
}
export class UIAbility {
  context: common.UIAbilityContext;
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void;
  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void;
  onDestroy(): void;
  onWindowStageCreate(windowStage: window.WindowStage): void;
  onWindowStageDestroy(): void;
  onForeground(): void;
  onConfigurationUpdate(config: Configuration): void;
  onBackground(): void;
}
import { window } from './kit.ArkUI';
export interface Configuration { colorMode?: ConfigurationConstant.ColorMode }
export namespace ConfigurationConstant { enum ColorMode { COLOR_MODE_NOT_SET = -1, COLOR_MODE_DARK = 0, COLOR_MODE_LIGHT = 1 } }
export namespace bundleManager {
  enum BundleFlag { GET_BUNDLE_INFO_DEFAULT = 0 }
  interface BundleInfo { name: string; versionName: string; versionCode: number }
  function getBundleInfoForSelfSync(bundleFlags: number): BundleInfo;
}
export interface WantAgent { readonly __wantAgent?: number }
export namespace wantAgent {
  enum OperationType { START_ABILITY = 1 }
  enum WantAgentFlags { UPDATE_PRESENT_FLAG = 3 }
  interface WantAgentInfo { wants: Want[]; actionType?: OperationType; requestCode: number; actionFlags?: WantAgentFlags[]; wantAgentFlags?: WantAgentFlags[] }
  function getWantAgent(info: WantAgentInfo): Promise<WantAgent>;
}
