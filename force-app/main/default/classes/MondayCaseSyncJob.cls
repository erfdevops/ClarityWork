/**
 * Background job that posts Cases to Monday.com (see MondayCaseService). Callouts can't run inside
 * a Case save, so the trigger hands the Case Ids to this job. It sends a few Cases per run (each
 * Case takes several Monday calls) and chains itself for the rest.
 */
public class MondayCaseSyncJob implements Queueable, Database.AllowsCallouts {

    @TestVisible
    private static final Integer PER_RUN = 10;

    private final List<Id> caseIds;

    public MondayCaseSyncJob(List<Id> caseIds) {
        this.caseIds = caseIds;
    }

    public void execute(QueueableContext ctx) {
        List<Id> now = new List<Id>();
        List<Id> later = new List<Id>();
        for (Id i : caseIds) {
            if (now.size() < PER_RUN) now.add(i); else later.add(i);
        }
        MondayCaseService.syncCases(now);
        if (!later.isEmpty() && !Test.isRunningTest()) System.enqueueJob(new MondayCaseSyncJob(later));
    }

    // Queues the Cases unless this transaction can't start another job (then they're skipped and
    // can be re-sent later by the reconcile); never blocks the Case save.
    // A Case queued once per transaction is enough: the job reads its final state after the save
    // (e.g. inserted, then re-owned by a flow in the same save would otherwise post two items).
    private static Set<Id> queued = new Set<Id>();

    public static void enqueue(List<Id> caseIds) {
        if (caseIds == null || caseIds.isEmpty()) return;
        List<Id> fresh = new List<Id>();
        for (Id i : caseIds) if (queued.add(i)) fresh.add(i);
        if (fresh.isEmpty()) return;
        if (Limits.getQueueableJobs() >= Limits.getLimitQueueableJobs()) return;
        System.enqueueJob(new MondayCaseSyncJob(fresh));
    }
}
