/**
 * Sends Cases to Monday.com in the background (MondayCaseSyncJob):
 *  - new Cases that match an active Monday Case Route,
 *  - Cases whose owner changes, so the item follows the owner (owner column, or the new owner's
 *    board), and a Case that was waiting on a queue/board posts once a person with a board owns it.
 * The job reads the Case after the save completes, so it sees the owner the assignment rule and
 * Case flows settled on. Routing rules live in Custom Metadata (Monday_Case_Route__mdt).
 */
trigger MondayCaseTrigger on Case (after insert, after update) {
    List<Id> toSync = new List<Id>();
    if (Trigger.isInsert) {
        if (MondayCaseService.activeRoutes().isEmpty()) return;
        for (Case c : Trigger.new) {
            if (MondayCaseService.routeFor(c) != null) toSync.add(c.Id);
        }
    } else {
        for (Case c : Trigger.new) {
            Case old = Trigger.oldMap.get(c.Id);
            if (c.OwnerId == old.OwnerId) continue;
            if (String.isNotBlank(c.Monday_Item_Id__c) || MondayCaseService.routeFor(c) != null) toSync.add(c.Id);
        }
    }
    MondayCaseSyncJob.enqueue(toSync);
}
