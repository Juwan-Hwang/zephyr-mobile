import { common, WantAgent } from './kit.AbilityKit';
export namespace notificationManager {
  enum SlotType { SERVICE_INFORMATION = 2, LIVE_VIEW = 4 }
  enum ContentType { NOTIFICATION_CONTENT_BASIC_TEXT = 0, NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW = 8 }
  interface NotificationSystemLiveViewContent { typeCode: number; title: string; text: string; additionalText?: string }
  interface NotificationContent { notificationContentType?: ContentType; systemLiveView?: NotificationSystemLiveViewContent }
  interface NotificationTemplate { name: string; data: Record<string, Object> }
  interface NotificationActionButton { title: string; wantAgent: WantAgent }
  interface NotificationRequest {
    content: NotificationContent; id?: number; notificationSlotType?: SlotType; template?: NotificationTemplate; isAlertOnce?: boolean;
    isOngoing?: boolean; wantAgent?: WantAgent; actionButtons?: NotificationActionButton[];
  }
  function publish(request: NotificationRequest): Promise<void>;
  function isNotificationEnabled(): Promise<boolean>;
  function requestEnableNotification(context: common.UIAbilityContext): Promise<void>;
}
