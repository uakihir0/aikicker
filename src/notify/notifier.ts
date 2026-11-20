export interface EscalationNotice {
  target: string;
  repos: string[];
  sessionUrl: string | null;
  reason: string;
  /** What the human is asked to decide / answer. */
  question: string;
}

export interface OpenedEscalation {
  /** Conversation handle (Discord thread ID) used to read human replies later. */
  threadId?: string;
  /** Last message already seen in the thread (the opener itself). */
  lastSeenId?: string;
}

export interface HumanReply {
  id: string;
  authorId: string;
  authorName: string;
  content: string;
}

/**
 * Channel used to reach humans. Implementations that cannot receive replies
 * (e.g. log-only) return no threadId and never produce replies.
 */
export interface Notifier {
  readonly canReceiveReplies: boolean;
  openEscalation(notice: EscalationNotice): Promise<OpenedEscalation>;
  /** Replies posted after `afterId`, oldest first, already filtered to allowed humans. */
  fetchReplies(threadId: string, afterId: string | undefined): Promise<HumanReply[]>;
  postToThread(threadId: string, text: string): Promise<void>;
  /** One-off informational message (e.g. goal achieved). */
  announce(text: string): Promise<void>;
}

/** Fallback notifier that only writes to the log. */
export class LogNotifier implements Notifier {
  readonly canReceiveReplies = false;
  private readonly log: (msg: string) => void;
  constructor(log: (msg: string) => void) {
    this.log = log;
  }

  async openEscalation(n: EscalationNotice): Promise<OpenedEscalation> {
    this.log(`ESCALATION [${n.target}] ${n.reason}\n  question: ${n.question}\n  session: ${n.sessionUrl ?? "-"}`);
    return {};
  }
  async fetchReplies(): Promise<HumanReply[]> {
    return [];
  }
  async postToThread(_threadId: string, text: string): Promise<void> {
    this.log(text);
  }
  async announce(text: string): Promise<void> {
    this.log(text);
  }
}
