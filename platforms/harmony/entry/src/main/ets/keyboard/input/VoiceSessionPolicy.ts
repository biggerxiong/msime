/** Whether a new provider may claim the keyboard's single microphone session. */
export class VoiceSessionPolicy {
  /** `tencent` 是后加的可选参数，旧的五参数调用仍按原来的四种识别器判断。 */
  static canStart(doubao: boolean, httpAsr: boolean, local: boolean, capture: boolean,
    engineBusy: boolean, tencent: boolean = false): boolean {
    return !doubao && !httpAsr && !local && !tencent && !capture && !engineBusy;
  }
}
