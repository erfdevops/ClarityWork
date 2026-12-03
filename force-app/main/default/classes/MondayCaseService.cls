/**
 * Service Console Case → Monday.com.
 *
 * When a Case is created, it is matched to a Monday_Case_Route__mdt row (record type / Case type /
 * origin) and one parent item is posted for it:
 *   - Board: the route's Board_Id__c when set (a shared team board); when blank, the board the Case
 *     OWNER connected in Clarity Work (Monday_Board__c). So the Salesforce assignment rule that picks
 *     the counselor also picks the Monday board.
 *   - Group: the route's Group_Name__c, else the Case Type (else the record type); created if missing.
 * Monday then takes over:
 *   - automations on the board fire on "item created in this group" or on the Initial Status set here,
 *   - or the item is copied from a template item that already has its subitems (Template_Item_Id__c;
 *     fixed-board routes only, since a copy lands on the template's own board),
 *   - or Salesforce adds the subitems listed on the route (Subitems__c).
 * The item is assigned to the Case owner (matched by email).
 * Owner changes: a Case reassigned to someone with a different board is re-posted on that board and
 * the old item archived; a fixed-board item just changes owner. A queue-owned Case on an owner-board
 * route waits ("Waiting for Owner") and is posted when a person takes it.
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
            if (r.Active__c) routes.add(r);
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

    public static final String STATUS_WAITING  = 'Waiting for Owner';
    public static final String STATUS_NO_BOARD = 'No Board';

    // Posts each Case that has no Monday item yet; for Cases already posted, refreshes the item's
    // name and owner, or re-posts it on the new owner's board. Callouts first, then one DML.
    public static void syncCases(List<Id> caseIds) {
        List<Case> cases = [
            SELECT Id, CaseNumber, Subject, Description, Type, Origin, RecordTypeId, OwnerId,
                   ContactId, Contact.Name, Monday_Item_Id__c, Monday_Board_Id__c, Monday_Item_URL__c
            FROM Case WHERE Id IN :caseIds
        ];
        Map<Id, Monday_Case_Route__mdt> routes = new Map<Id, Monday_Case_Route__mdt>();
        Set<String> fixedNames = new Set<String>();
        for (Case c : cases) {
            Monday_Case_Route__mdt r = routeFor(c);
            routes.put(c.Id, r);
            if (r != null && String.isNotBlank(r.Assign_To__c)) fixedNames.add(r.Assign_To__c.trim().toLowerCase());
        }
        Map<Id, User> owners = ownerUsers(cases);
        Map<String, User> fixedUsers = usersByUsername(fixedNames);
        Set<Id> assigneeIds = new Set<Id>(owners.keySet());
        for (User u : fixedUsers.values()) assigneeIds.add(u.Id);
        Map<Id, String> userBoards = ownerBoards(assigneeIds);
        Map<String, BoardInfo> boards = new Map<String, BoardInfo>();
        Map<String, String> mondayUsers = new Map<String, String>();
        List<Case> updates = new List<Case>();

        for (Case c : cases) {
            Case upd = new Case(Id = c.Id);
            try {
                Monday_Case_Route__mdt route = routes.get(c.Id);
                // Who the Monday item belongs to: the route's fixed assignee, else the Case owner
                Boolean fixed = route != null && String.isNotBlank(route.Assign_To__c);
                User owner = fixed ? fixedUsers.get(route.Assign_To__c.trim().toLowerCase()) : owners.get(c.OwnerId);
                if (fixed && owner == null) {
                    throw new MondayApiClient.MondayException('Monday Case Route ' + route.DeveloperName
                        + ': no active Salesforce user with username ' + route.Assign_To__c.trim() + '.');
                }
                Boolean ownerBoardRoute = route != null && String.isBlank(route.Board_Id__c);
                String target = route == null ? null
                    : (ownerBoardRoute ? (owner == null ? null : userBoards.get(owner.Id)) : route.Board_Id__c.trim());
                String mondayUserId = mondayUserFor(mondayUsers, owner == null ? null : owner.Email);
                Boolean linked = String.isNotBlank(c.Monday_Item_Id__c);

                if (linked && !(ownerBoardRoute && target != null && target != c.Monday_Board_Id__c)) {
                    // Same board: just keep the item's owner and name current
                    BoardInfo b = board(boards, c.Monday_Board_Id__c);
                    Map<String, Object> vals = ownerValue(b, mondayUserId);
                    vals.put('name', itemName(c));
                    MondayApiClient.updateItem(c.Monday_Board_Id__c, c.Monday_Item_Id__c, JSON.serialize(vals));
                } else if (route == null) {
                    upd.Monday_Sync_Status__c = 'No Route';
                    upd.Monday_Sync_Error__c  = 'No active Monday Case Route matches this Case.';
                    updates.add(upd);
                    continue;
                } else if (target == null) {
                    upd.Monday_Sync_Status__c = owner == null ? STATUS_WAITING : STATUS_NO_BOARD;
                    upd.Monday_Sync_Error__c  = owner == null
                        ? 'Owned by a queue; posts to Monday when a person takes the Case.'
                        : (owner.Name + ' has no Monday board connected in Clarity Work.').left(255);
                    updates.add(upd);
                    continue;
                } else {
                    // New item, or the Case moved to someone with a different board
                    BoardInfo b = board(boards, target);
                    String itemId = postCase(c, route, target, b, mondayUserId);
                    if (linked) {
                        try { MondayApiClient.archiveItem(c.Monday_Item_Id__c); } catch (Exception e) { /* old item may already be gone */ }
                    }
                    upd.Monday_Item_Id__c  = itemId;
                    upd.Monday_Board_Id__c = target;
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

    // Group for the Case: the route's group, else the Case Type, else the record type name
    @TestVisible
    private static String groupNameFor(Case c, Monday_Case_Route__mdt route) {
        if (String.isNotBlank(route.Group_Name__c)) return route.Group_Name__c.trim();
        if (String.isNotBlank(c.Type)) return c.Type.trim();
        Schema.RecordTypeInfo info = c.RecordTypeId == null ? null
            : Schema.SObjectType.Case.getRecordTypeInfosById().get(c.RecordTypeId);
        return info == null ? null : info.getName();
    }

    // Creates (or copies from the template) the parent item, places it, and adds route subitems; returns its Id
    private static String postCase(Case c, Monday_Case_Route__mdt route, String boardId, BoardInfo b, String mondayUserId) {
        String groupName = groupNameFor(c, route);
        String groupId = String.isBlank(groupName) ? null : MondayService.groupIdFor(b.raw, groupName);
        if (groupId == null && String.isNotBlank(groupName)) {
            groupId = MondayApiClient.createGroup(boardId, groupName.left(255));
            b.addGroup(groupId, groupName);
        }
        if (groupId == null) groupId = b.topGroupId;

        Map<String, Object> vals = columnValues(c, route, b, mondayUserId);
        String itemId;
        // A template copy lands on the template's own board, so templates apply to fixed-board routes only
        if (String.isNotBlank(route.Template_Item_Id__c) && String.isNotBlank(route.Board_Id__c)) {
            itemId = MondayApiClient.duplicateItem(boardId, route.Template_Item_Id__c.trim());
            vals.put('name', itemName(c));
            MondayApiClient.updateItem(boardId, itemId, JSON.serialize(vals));
            MondayApiClient.moveItemToGroup(itemId, groupId);
        } else {
            Map<String, Object> item = MondayApiClient.createItem(boardId, groupId, itemName(c), JSON.serialize(vals));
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

    // Case owners that are Users (queue owners are left out)
    private static Map<Id, User> ownerUsers(List<Case> cases) {
        Set<Id> userIds = new Set<Id>();
        for (Case c : cases) if (c.OwnerId != null && c.OwnerId.getSObjectType() == User.SObjectType) userIds.add(c.OwnerId);
        return new Map<Id, User>([SELECT Id, Name, Email FROM User WHERE Id IN :userIds]);
    }

    // Route assignees by username. A sandbox appends ".<sandbox>" to usernames, so the route's value
    // (e.g. tgreen@dallaserf.org) matches the exact username or that username plus a sandbox suffix.
    private static Map<String, User> usersByUsername(Set<String> names) {
        Map<String, User> result = new Map<String, User>();
        if (names.isEmpty()) return result;
        List<String> patterns = new List<String>();
        for (String n : names) patterns.add(n + '%');
        for (User u : [SELECT Id, Name, Email, Username FROM User WHERE IsActive = true AND Username LIKE :patterns]) {
            String un = u.Username.toLowerCase();
            for (String n : names) {
                if (un == n || un.startsWith(n + '.')) result.put(n, u);
            }
        }
        return result;
    }

    // User Id → Monday board Id they connected in Clarity Work (latest if several)
    private static Map<Id, String> ownerBoards(Set<Id> userIds) {
        Map<Id, String> result = new Map<Id, String>();
        for (Monday_Board__c b : [SELECT OwnerId, Board_Id__c FROM Monday_Board__c
                                  WHERE OwnerId IN :userIds AND Board_Id__c != null
                                  ORDER BY LastModifiedDate ASC]) {
            result.put(b.OwnerId, b.Board_Id__c.trim());   // ascending, so the latest wins
        }
        return result;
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
