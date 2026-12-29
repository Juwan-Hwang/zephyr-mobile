/*
 * 契约 §16.b① 的唯一权威表：core-ohos 抛出的 Error（message = '<MobileError 变体名>: <详情>'，Cancelled 只有变体名，
 * 见 apps/harmony/native/core-ohos/src/support.rs to_napi）→ ErrorCode。先看“调用处覆盖”，没有覆盖的用默认列。
 * 对照 Android core-engine ErrorMapping.kt；tests/node/cases/coreerrors.mjs 逐行比对契约表。
 * 纯逻辑，不 import libcore_ohos.so，node 侧可测。
 */
import { ErrorCode } from './Model';
import { ZephyrError } from './ZephyrEngine';

/** core-mobile MobileError 的变体名（napi message 前缀）。 */
export enum CoreErrorKind {
  IO = 'Io',
  INVALID = 'Invalid',
  CORRUPT = 'Corrupt',
  NOT_FOUND = 'NotFound',
  RULE_INPUT_INVALID = 'RuleInputInvalid',
  SUBSCRIPTION_INVALID = 'SubscriptionInvalid',
  STALE_TOKEN = 'StaleToken',
  SUBSCRIPTION_NOT_FOUND = 'SubscriptionNotFound',
  SCENE_NOT_FOUND = 'SceneNotFound',
  NOT_RUNNING = 'NotRunning',
  CANCELLED = 'Cancelled'
}

/** 契约表点名了覆盖的调用；OTHER = 其余所有调用。 */
export enum CoreCall {
  OTHER = 'other',
  PARSE_IMPORT_PAYLOAD = 'parseImportPayload',
  IMPORT_SUBSCRIPTION = 'importSubscription',
  PREVIEW_SUBSCRIPTION_UPDATE = 'previewSubscriptionUpdate',
  UPDATE_SUBSCRIPTION = 'updateSubscription',
  TEST_RULE = 'testRule',
  OVERRIDE_HOST = 'overrideHost',
  CONNECTION_TRACE = 'connectionTrace',
  HOST_TRACE = 'hostTrace',
  SET_SCENE_NODE_FILTER = 'setSceneNodeFilter',
  NODE = 'node',
  NODE_DETAIL = 'nodeDetail',
  SCENE_CANDIDATES = 'sceneCandidates',
  GROUP_MEMBERS = 'groupMembers',
  SELECT_IN_GROUP = 'selectInGroup',
  TEST_GROUP = 'testGroup',
  /** 启动时读的两个（遇 Corrupt 平台先 rebuildFromSubscriptions 一次，仍失败才报 internal）。 */
  NODE_INDEX = 'nodeIndex',
  RULE_STATS = 'ruleStats',
  /** §26.e：`Invalid` 且消息含 `override_invalid:` → override_invalid。 */
  SET_OVERRIDE_SCRIPT = 'setOverrideScript',
  /** §26.e：`testOverrideScript` 的样本无效 → subscription_invalid（SubscriptionInvalid 本来就映射到它）。 */
  TEST_OVERRIDE_SCRIPT = 'testOverrideScript'
}

const KINDS: CoreErrorKind[] = [
  CoreErrorKind.IO, CoreErrorKind.INVALID, CoreErrorKind.CORRUPT, CoreErrorKind.NOT_FOUND, CoreErrorKind.RULE_INPUT_INVALID,
  CoreErrorKind.SUBSCRIPTION_INVALID, CoreErrorKind.STALE_TOKEN, CoreErrorKind.SUBSCRIPTION_NOT_FOUND,
  CoreErrorKind.SCENE_NOT_FOUND, CoreErrorKind.NOT_RUNNING, CoreErrorKind.CANCELLED
];

export class CoreErrors {
  /** message 的变体前缀；不是 core-ohos 的错误（napi 自身、join 失败、平台异常）→ undefined。 */
  static kindOf(message: string): CoreErrorKind | undefined {
    const i = message.indexOf(':');
    const head = i < 0 ? message.trim() : message.substring(0, i).trim();
    for (const k of KINDS) {
      if (k === head) {
        return k;
      }
    }
    return undefined;
  }

  /** `os error 28` / `No space left` / `ENOSPC` → storage_full（任何调用）。 */
  static isNoSpace(message: string): boolean {
    const m = message.toLowerCase();
    return m.indexOf('os error 28') >= 0 || m.indexOf('no space left') >= 0 || message.indexOf('ENOSPC') >= 0;
  }

  /** 核心的“节点库未建立”（还没有订阅）。 */
  static isNoStore(message: string): boolean {
    return message.indexOf('节点库未建立') >= 0;
  }

  static map(kind: CoreErrorKind | undefined, message: string, call: CoreCall): ErrorCode {
    switch (kind) {
      case CoreErrorKind.IO:
        return CoreErrors.isNoSpace(message) ? ErrorCode.STORAGE_FULL : ErrorCode.INTERNAL;
      case CoreErrorKind.INVALID:
        if (call === CoreCall.PARSE_IMPORT_PAYLOAD || call === CoreCall.IMPORT_SUBSCRIPTION ||
          call === CoreCall.PREVIEW_SUBSCRIPTION_UPDATE || call === CoreCall.UPDATE_SUBSCRIPTION) {
          return ErrorCode.SUBSCRIPTION_INVALID;
        }
        if (call === CoreCall.TEST_RULE || call === CoreCall.OVERRIDE_HOST || call === CoreCall.CONNECTION_TRACE ||
          call === CoreCall.SET_SCENE_NODE_FILTER) {
          return ErrorCode.RULE_INPUT_INVALID;
        }
        if (call === CoreCall.SET_OVERRIDE_SCRIPT && message.indexOf('override_invalid:') >= 0) {
          return ErrorCode.OVERRIDE_INVALID;
        }
        return ErrorCode.INTERNAL;
      case CoreErrorKind.CORRUPT:
        return ErrorCode.INTERNAL;
      case CoreErrorKind.NOT_FOUND:
        if (CoreErrors.isNoStore(message)) {
          return ErrorCode.SUBSCRIPTION_NOT_FOUND;
        }
        if (call === CoreCall.NODE || call === CoreCall.NODE_DETAIL || call === CoreCall.SCENE_CANDIDATES ||
          call === CoreCall.HOST_TRACE || call === CoreCall.CONNECTION_TRACE) {
          return ErrorCode.NODE_NOT_FOUND;
        }
        if (call === CoreCall.GROUP_MEMBERS || call === CoreCall.SELECT_IN_GROUP || call === CoreCall.TEST_GROUP) {
          return ErrorCode.GROUP_NOT_FOUND;
        }
        return ErrorCode.INTERNAL;
      case CoreErrorKind.RULE_INPUT_INVALID:
        return ErrorCode.RULE_INPUT_INVALID;
      case CoreErrorKind.SUBSCRIPTION_INVALID:
        return ErrorCode.SUBSCRIPTION_INVALID;
      case CoreErrorKind.STALE_TOKEN:
        return ErrorCode.STALE_TOKEN;
      case CoreErrorKind.SUBSCRIPTION_NOT_FOUND:
        return ErrorCode.SUBSCRIPTION_NOT_FOUND;
      case CoreErrorKind.SCENE_NOT_FOUND:
        return ErrorCode.SCENE_NOT_FOUND;
      case CoreErrorKind.NOT_RUNNING:
        return ErrorCode.NOT_RUNNING;
      case CoreErrorKind.CANCELLED:
        return ErrorCode.CANCELLED;
      default:
        // 非核心错误：平台 I/O 也按 ENOSPC 判断（§16.b①），其余 internal。
        return CoreErrors.isNoSpace(message) ? ErrorCode.STORAGE_FULL : ErrorCode.INTERNAL;
    }
  }

  /** 任意异常 → ZephyrError。已是 ZephyrError（平台层自己抛的）原样返回。message 原文只进日志（§0.5）。 */
  static from(e: Object | undefined, call: CoreCall): ZephyrError {
    if (e instanceof ZephyrError) {
      return e;
    }
    const message = e instanceof Error ? (e as Error).message : String(e);
    return new ZephyrError(CoreErrors.map(CoreErrors.kindOf(message), message, call), message);
  }
}
