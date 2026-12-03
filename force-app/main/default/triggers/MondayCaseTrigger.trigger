/**
 * Sends Cases to Monday.com in the background (MondayCaseSyncJob):
 *  - new Cases that match an active Monday Case Route,
 *  - already-posted Cases whose owner changes (e.g. a queue Case is taken), so the item's owner follows.
 * Routing rules live in Custom Metadata (Monday_Case_Route__mdt); no Case is sent when no route matches.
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
            if (String.isNotBlank(c.Monday_Item_Id__c) && c.OwnerId != old.OwnerId) toSync.add(c.Id);
        }
    }
    MondayCaseSyncJob.enqueue(toSync);
}
