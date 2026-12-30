// A timer or an alarm asked for out loud: "set a timer for ten minutes", "wake me up at seven". The rules are shared with the phone: they are in
// ../shared/prompts/rules.mjs.
import { rules } from "./shared.mjs";

export const { TIMER_MAX, lengthSaid, timerSaid, alarmSaid } = rules;
