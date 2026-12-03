/**
 * Service Console Case → Monday.com.
 *
 * When a Case is created, it is matched to a Monday_Case_Route__mdt row (record type / Case type /
 * origin) and one parent item is posted to that row's board and group. Monday then takes over:
 *   - automations on the board fire on "item created in this group" or on the Initial Status set here,
 *   - or the item is copied from a template item that already has its subitems (Template_Item_Id__c),
 *   - or Salesforce adds the subitems listed on the route (Subitems__c).
 * The item is assigned to the Case owner (matched by email). A queue-owned Case gets an unassigned
 * item; when a person takes the Case, the item's owner is filled in.
 *
 * Runs in MondayCaseSyncJob (background), through the shared "Monday" connection, so it works for
 * Cases created by the Agentforce agent. Monday failures are recorded on the Case, never thrown.
 * Without sharing: this is a system integration and must see every Case it is asked to post.
 */
public without sharing class MondayCaseService {

    public static final String LINK_COLUMN_TITLE    = 'Salesforce';
    public static final String DESC_COLUMN_TITLE    = 'Description';
    public static final String CASE_NO_COLUMN_TITLE = 'Case Number';
    public static final String MEMBER_COLUMN_TITLE  = 'Member';

    @TestVisible
    private static List<Monday_Case_Route__mdt> testRoutes;

    // ─── Routing ─────────────────────────────────────────────────────────────

    public static List<Monday_Case_Route__mdt> activeRoutes() {
        if (testRoutes != null) return testRoutes;
        List<Monday_Case_Route__mdt> routes = new List<Monday_Case_Route__mdt>();
        for (Monday_Case_Route__mdt r : Monday_Case_Route__mdt.getAll().values()) {
            if (r.Active__c && String.isNotBlank(r.Board_Id__c)) routes.add(r);
        }
        return routes;
    }

    // Most specific active route matching the Case (blank route values match anything), or null
    public static Monday_Case_Route__mdt routeFor(Case c) {
        String recordType = recordTypeName(c.RecordTypeId);
        Monday_Case_Route__mdt best;
        Integer bestScore = -1;
        for (Monday_Case_Route__mdt r : activeRoutes()) {
            Integer score = 0;
            if (String.isNotBlank(r.Record_Type__c)) { if (!same(r.Record_Type__c, recordType)) continue; score++; }
            if (String.isNotBlank(r.Case_Type__c))   { if (!same(r.Case_Type__c, c.Type))      continue; score++; }
            if (String.isNotBlank(r.Origin__c))      { if (!same(r.Origin__c, c.Origin))       continue; score++; }
            Boolean better = score > bestScore
                || (score == bestScore && sortOrder(r) < sortOrder(best));
            if (better) { best = r; bestScore = score; }
        }
        return best;
    }

    private static Decimal sortOrder(Monday_Case_Route__mdt r) {
        return (r == null || r.Sort_Order__c == null) ? 9999 : r.Sort_Order__c;
    }

    private static Boolean same(String a, String b) {
        return a != null && b != null && a.trim().equalsIgnoreCase(b.trim());
    }

    private static String recordTypeName(Id recordTypeId) {
        if (recordTypeId == null) return null;
        Schema.RecordTypeInfo info = Schema.SObjectType.Case.getRecordTypeInfosById().get(recordTypeId);
        return info == null ? null : info.getDeveloperName();
    }

    // ─── Sync ────────────────────────────────────────────────────────────────

    // Posts each Case that has no Monday item yet; for Cases already posted, refreshes the item's
    // name and owner (e.g. after a queue-owned Case is taken). Callouts first, then one DML.
    public static void syncCases(List<Id> caseIds) {
        List<Case> cases = [
            SELECT Id, CaseNumber, Subject, Description, Type, Origin, RecordTypeId, OwnerId,
                   ContactId, Contact.Name, Monday_Item_Id__c, Monday_Board_Id__c, Monday_Item_URL__c
            FROM Case WHERE Id IN :caseIds
        ];
        Map<Id, String> ownerEmails = ownerEmails(cases);
        Map<String, BoardInfo> boards = new Map<String, BoardInfo>();
        Map<String, String> mondayUsers = new Map<String, String>();
        List<Case> updates = new List<Case>();

        for (Case c : cases) {
            Case upd = new Case(Id = c.Id);
            try {
                if (String.isNotBlank(c.Monday_Item_Id__c)) {
                    BoardInfo b = board(boards, c.Monday_Board_Id__c);
                    Map<String, Object> vals = ownerValue(b, mondayUserFor(mondayUsers, ownerEmails.get(c.OwnerId)));
                    vals.put('name', itemName(c));
                    MondayApiClient.updateItem(c.Monday_Board_Id__c, c.Monday_Item_Id__c, JSON.serialize(vals));
                } else {
                    Monday_Case_Route__mdt route = routeFor(c);
                    if (route == null) {
                        upd.Monday_Sync_Status__c = 'No Route';
                        upd.Monday_Sync_Error__c  = 'No active Monday Case Route matches this Case.';
                        updates.add(upd);
                        continue;
                    }
                    BoardInfo b = board(boards, route.Board_Id__c);
                    String itemId = postCase(c, route, b, mondayUserFor(mondayUsers, ownerEmails.get(c.OwnerId)));
                    upd.Monday_Item_Id__c  = itemId;
                    upd.Monday_Board_Id__c = route.Board_Id__c;
                    upd.Monday_Item_URL__c = b.url + '/pulses/' + itemId;
                }
                upd.Monday_Sync_Status__c = 'Synced';
                upd.Monday_Sync_Error__c  = null;
                upd.Monday_Last_Synced__c = System.now();
            } catch (Exception e) {
                upd.Monday_Sync_Status__c = 'Error';
                upd.Monday_Sync_Error__c  = e.getMessage().left(255);
            }
            updates.add(upd);
        }
        if (!updates.isEmpty()) update updates;
    }

    // Creates (or copies from the template) the parent item, places it, and adds route subitems; returns its Id
    private static String postCase(Case c, Monday_Case_Route__mdt route, BoardInfo b, String mondayUserId) {
        String groupId = String.isBlank(route.Group_Name__c) ? null : MondayService.groupIdFor(b.raw, route.Group_Name__c);
        if (groupId == null && String.isNotBlank(route.Group_Name__c)) {
            groupId = MondayApiClient.createGroup(route.Board_Id__c, route.Group_Name__c.trim().left(255));
            b.addGroup(groupId, route.Group_Name__c);
        }
        if (groupId == null) groupId = b.topGroupId;

        Map<String, Object> vals = columnValues(c, route, b, mondayUserId);
        String itemId;
        if (String.isNotBlank(route.Template_Item_Id__c)) {
            itemId = MondayApiClient.duplicateItem(route.Board_Id__c, route.Template_Item_Id__c.trim());
            vals.put('name', itemName(c));
            MondayApiClient.updateItem(route.Board_Id__c, itemId, JSON.serialize(vals));
            MondayApiClient.moveItemToGroup(itemId, groupId);
        } else {
            Map<String, Object> item = MondayApiClient.createItem(route.Board_Id__c, groupId, itemName(c), JSON.serialize(vals));
            itemId = String.valueOf(item.get('id'));
        }
        if (String.isNotBlank(route.Subitems__c)) {
            for (String line : route.Subitems__c.split('\n')) {
                if (String.isNotBlank(line)) MondayApiClient.createSubitem(itemId, line.trim().left(255));
            }
        }
        return itemId;
    }

    @TestVisible
    private static String itemName(Case c) {
        String subject = String.isBlank(c.Subject) ? (String.isBlank(c.Type) ? 'Case' : c.Type) : c.Subject;
        return (c.CaseNumber + ' - ' + subject).left(255);
    }

    // Only columns that exist on the board are filled; the integration never adds columns to team boards
    @TestVisible
    private static Map<String, Object> columnValues(Case c, Monday_Case_Route__mdt route, BoardInfo b, String mondayUserId) {
        Map<String, Object> vals = ownerValue(b, mondayUserId);
        if (b.statusColumn != null && String.isNotBlank(route.Initial_Status__c)) {
            String label = MondayService.matchLabel(new List<String>{ route.Initial_Status__c }, JSON.serialize(b.statusLabels));
            if (label != null) vals.put(b.statusColumn, new Map<String, Object>{ 'label' => label });
        }
        if (b.linkColumn != null) {
            vals.put(b.linkColumn, new Map<String, Object>{
                'url'  => URL.getOrgDomainUrl().toExternalForm() + '/lightning/r/Case/' + c.Id + '/view',
                'text' => 'Case ' + c.CaseNumber });
        }
        if (b.descColumn != null && String.isNotBlank(c.Description)) {
            vals.put(b.descColumn, new Map<String, Object>{ 'text' => c.Description.left(2000) });
        }
        if (b.caseNumberColumn != null) vals.put(b.caseNumberColumn, c.CaseNumber);
        if (b.memberColumn != null && c.ContactId != null && c.Contact != null) vals.put(b.memberColumn, c.Contact.Name);
        return vals;
    }

    // Owner people column: the person, or cleared when the Case has no person owner (queue)
    private static Map<String, Object> ownerValue(BoardInfo b, String mondayUserId) {
        Map<String, Object> vals = new Map<String, Object>();
        if (b.ownerColumn == null) return vals;
        List<Object> people = new List<Object>();
        if (String.isNotBlank(mondayUserId)) {
            people.add(new Map<String, Object>{ 'id' => Long.valueOf(mondayUserId), 'kind' => 'person' });
        }
        vals.put(b.ownerColumn, new Map<String, Object>{ 'personsAndTeams' => people });
        return vals;
    }

    // Case owners that are Users (queues have no email here) → email
    private static Map<Id, String> ownerEmails(List<Case> cases) {
        Set<Id> userIds = new Set<Id>();
        for (Case c : cases) if (c.OwnerId != null && c.OwnerId.getSObjectType() == User.SObjectType) userIds.add(c.OwnerId);
        Map<Id, String> emails = new Map<Id, String>();
        for (User u : [SELECT Id, Email FROM User WHERE Id IN :userIds]) emails.put(u.Id, u.Email);
        return emails;
    }

    private static String mondayUserFor(Map<String, String> cache, String email) {
        if (String.isBlank(email)) return null;
        String key = email.toLowerCase();
        if (!cache.containsKey(key)) {
            String id;
            try { id = MondayApiClient.findUserIdByEmail(email); } catch (Exception e) { id = null; }
            cache.put(key, id);
        }
        return cache.get(key);
    }

    private static BoardInfo board(Map<String, BoardInfo> cache, String boardId) {
        if (!cache.containsKey(boardId)) {
            Map<String, Object> raw = MondayApiClient.getBoard(boardId);
            if (raw == null) throw new MondayApiClient.MondayException('Monday.com board ' + boardId + ' was not found or is not shared with the integration account.');
            cache.put(boardId, new BoardInfo(raw));
        }
        return cache.get(boardId);
    }

    // A board's url, groups and the columns this integration fills, found by column title/type
    @TestVisible
    private class BoardInfo {
        Map<String, Object> raw;
        String url, topGroupId, statusColumn, ownerColumn, linkColumn, descColumn, caseNumberColumn, memberColumn;
        List<String> statusLabels = new List<String>();

        BoardInfo(Map<String, Object> raw) {
            this.raw = raw;
            this.url = (String) raw.get('url');
            List<Object> groups = (List<Object>) raw.get('groups');
            if (groups != null && !groups.isEmpty()) topGroupId = (String) ((Map<String, Object>) groups[0]).get('id');
            for (Object o : (List<Object>) raw.get('columns')) {
                Map<String, Object> col = (Map<String, Object>) o;
                String type  = (String) col.get('type');
                String title = ((String) col.get('title')).trim().toLowerCase();
                String id    = (String) col.get('id');
                if (type == 'status' && (title == 'status' || statusColumn == null) && !title.contains('priority')) {
                    statusColumn = id;
                    statusLabels = MondayService.labelsOf(col);
                } else if (type == 'people' && ownerColumn == null
                           && (title.contains('owner') || title.contains('assign') || title == 'person')) {
                    ownerColumn = id;
                } else if (type == 'link' && title.startsWith(LINK_COLUMN_TITLE.toLowerCase())) {
                    linkColumn = id;
                } else if (type == 'long_text' && title == DESC_COLUMN_TITLE.toLowerCase()) {
                    descColumn = id;
                } else if (type == 'text' && title == CASE_NO_COLUMN_TITLE.toLowerCase()) {
                    caseNumberColumn = id;
                } else if (type == 'text' && title == MEMBER_COLUMN_TITLE.toLowerCase()) {
                    memberColumn = id;
                }
            }
        }

        void addGroup(String id, String title) {
            ((List<Object>) raw.get('groups')).add(new Map<String, Object>{ 'id' => id, 'title' => title });
        }
    }
}
