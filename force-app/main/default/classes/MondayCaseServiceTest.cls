@IsTest
private class MondayCaseServiceTest {

    // Canned Monday.com responses; records every request body
    private class Mock implements HttpCalloutMock {
        Boolean fail = false;
        List<String> bodies = new List<String>();

        Boolean sent(String operation, String text) {
            for (String b : bodies) if (b.contains(operation) && b.contains(text)) return true;
            return false;
        }
        Integer count(String operation) {
            Integer n = 0;
            for (String b : bodies) if (b.contains(operation)) n++;
            return n;
        }

        public HttpResponse respond(HttpRequest req) {
            String body = req.getBody();
            bodies.add(body);
            HttpResponse res = new HttpResponse();
            if (fail) {
                res.setStatusCode(401);
                res.setBody('{"error_message":"Not Authenticated"}');
                return res;
            }
            res.setStatusCode(200);
            Object data;
            if (body.contains('create_subitem')) {
                data = new Map<String, Object>{ 'create_subitem' => new Map<String, Object>{ 'id' => '701' } };
            } else if (body.contains('duplicate_item')) {
                data = new Map<String, Object>{ 'duplicate_item' => new Map<String, Object>{ 'id' => '900' } };
            } else if (body.contains('change_multiple_column_values')) {
                data = new Map<String, Object>{ 'change_multiple_column_values' => new Map<String, Object>{ 'id' => '1' } };
            } else if (body.contains('move_item_to_group')) {
                data = new Map<String, Object>{ 'move_item_to_group' => new Map<String, Object>{ 'id' => '1' } };
            } else if (body.contains('create_group')) {
                data = new Map<String, Object>{ 'create_group' => new Map<String, Object>{ 'id' => 'grp_new' } };
            } else if (body.contains('create_item')) {
                data = new Map<String, Object>{ 'create_item' => new Map<String, Object>{
                    'id' => '555', 'url' => 'https://dallaserf.monday.com/boards/123/pulses/555' } };
            } else if (body.contains('users (emails')) {
                data = new Map<String, Object>{ 'users' => new List<Object>{ new Map<String, Object>{ 'id' => '77' } } };
            } else if (body.contains('boards (ids')) {
                data = new Map<String, Object>{ 'boards' => new List<Object>{ board() } };
            } else {
                data = new Map<String, Object>();
            }
            res.setBody(JSON.serialize(new Map<String, Object>{ 'data' => data }));
            return res;
        }
    }

    private static Map<String, Object> board() {
        return new Map<String, Object>{
            'id' => '123', 'name' => 'Member Services', 'url' => 'https://dallaserf.monday.com/boards/123',
            'groups' => new List<Object>{
                new Map<String, Object>{ 'id' => 'topics', 'title' => 'New Cases' },
                new Map<String, Object>{ 'id' => 'grp_ms', 'title' => 'Member Service' }
            },
            'columns' => new List<Object>{
                col('status', 'Status', 'status', '{"labels":{"0":"Working on it","1":"Done","5":"New Case"}}'),
                col('person', 'Owner', 'people', '{}'),
                col('link', 'Salesforce Case', 'link', '{}'),
                col('desc', 'Description', 'long_text', '{}'),
                col('caseno', 'Case Number', 'text', '{}'),
                col('member', 'Member', 'text', '{}')
            }
        };
    }

    private static Map<String, Object> col(String id, String title, String type, String settings) {
        return new Map<String, Object>{ 'id' => id, 'title' => title, 'type' => type, 'settings_str' => settings };
    }

    private static Monday_Case_Route__mdt route(String name, String caseType, String origin) {
        return new Monday_Case_Route__mdt(DeveloperName = name, Active__c = true, Board_Id__c = '123',
            Case_Type__c = caseType, Origin__c = origin, Group_Name__c = 'Member Service',
            Initial_Status__c = 'New Case');
    }

    private static Case newCase(String type, String origin) {
        return new Case(Subject = 'Address change', Type = type, Origin = origin, Status = 'New',
                        Description = 'Member called to update address.');
    }

    @IsTest
    static void mostSpecificRouteWins() {
        Monday_Case_Route__mdt anyCase   = route('Any', null, null);
        Monday_Case_Route__mdt byType    = route('ByType', 'Information Change', null);
        Monday_Case_Route__mdt byBoth    = route('ByBoth', 'Information Change', 'AI Agent - Phone');
        Monday_Case_Route__mdt otherType = route('Other', 'Estimate Request', null);
        MondayCaseService.testRoutes = new List<Monday_Case_Route__mdt>{ anyCase, byType, byBoth, otherType };

        Assert.areEqual('ByBoth', MondayCaseService.routeFor(newCase('Information Change', 'AI Agent - Phone')).DeveloperName);
        Assert.areEqual('ByType', MondayCaseService.routeFor(newCase('information change', 'Phone')).DeveloperName, 'case-insensitive');
        Assert.areEqual('Any',    MondayCaseService.routeFor(newCase('Question', 'Web')).DeveloperName);

        MondayCaseService.testRoutes = new List<Monday_Case_Route__mdt>{ otherType };
        Assert.isNull(MondayCaseService.routeFor(newCase('Question', 'Web')), 'no matching route');
    }

    @IsTest
    static void newCasePostsItemWithColumnsAndSubitems() {
        Mock mock = new Mock();
        Test.setMock(HttpCalloutMock.class, mock);
        Monday_Case_Route__mdt r = route('MS', null, null);
        r.Subitems__c = 'Verify identity\n\nUpdate address in V3\n';
        MondayCaseService.testRoutes = new List<Monday_Case_Route__mdt>{ r };
        Contact member = new Contact(LastName = 'Rivera', FirstName = 'Ana');
        insert member;

        Test.startTest();
        Case c = newCase('Information Change', 'Phone');
        c.ContactId = member.Id;
        insert c;                       // trigger queues MondayCaseSyncJob
        Test.stopTest();                // job runs here

        c = [SELECT CaseNumber, Monday_Item_Id__c, Monday_Item_URL__c, Monday_Sync_Status__c, Monday_Board_Id__c FROM Case WHERE Id = :c.Id];
        Assert.areEqual('Synced', c.Monday_Sync_Status__c);
        Assert.areEqual('555', c.Monday_Item_Id__c);
        Assert.areEqual('123', c.Monday_Board_Id__c);
        Assert.areEqual('https://dallaserf.monday.com/boards/123/pulses/555', c.Monday_Item_URL__c);
        Assert.isTrue(mock.sent('create_item', 'grp_ms'), 'posted to the route group');
        Assert.isTrue(mock.sent('create_item', c.CaseNumber + ' - Address change'), 'item named Case number - subject');
        Assert.isTrue(mock.sent('create_item', 'New Case'), 'initial status set');
        Assert.isTrue(mock.sent('create_item', 'personsAndTeams') && mock.sent('create_item', '77'), 'assigned to owner');
        Assert.isTrue(mock.sent('create_item', '/lightning/r/Case/'), 'link back to the Case');
        Assert.isTrue(mock.sent('create_item', 'Ana Rivera'), 'member name');
        Assert.areEqual(2, mock.count('create_subitem'), 'blank checklist lines skipped');
        Assert.isTrue(mock.sent('create_subitem', 'Update address in V3'));
    }

    @IsTest
    static void templateRouteCopiesItemAndMovesIt() {
        Mock mock = new Mock();
        Test.setMock(HttpCalloutMock.class, mock);
        Monday_Case_Route__mdt r = route('Tmpl', null, null);
        r.Template_Item_Id__c = '42';
        r.Group_Name__c = 'Brand New Group';
        MondayCaseService.testRoutes = new List<Monday_Case_Route__mdt>{ r };

        Test.startTest();
        insert newCase('Information Change', 'Web');
        Test.stopTest();

        Case c = [SELECT Monday_Item_Id__c, Monday_Sync_Status__c FROM Case LIMIT 1];
        Assert.areEqual('Synced', c.Monday_Sync_Status__c);
        Assert.areEqual('900', c.Monday_Item_Id__c, 'the copy is linked, not the template');
        Assert.isTrue(mock.sent('duplicate_item', '42'));
        Assert.isTrue(mock.sent('create_group', 'Brand New Group'), 'missing group created');
        Assert.isTrue(mock.sent('move_item_to_group', 'grp_new'));
        Assert.isTrue(mock.sent('change_multiple_column_values', 'New Case'), 'columns set on the copy');
        Assert.areEqual(0, mock.count('create_item'));
    }

    @IsTest
    static void noRouteMeansNoJobAndJobRecordsNoRoute() {
        Mock mock = new Mock();
        Test.setMock(HttpCalloutMock.class, mock);
        MondayCaseService.testRoutes = new List<Monday_Case_Route__mdt>{ route('Other', 'Estimate Request', null) };
        Case c = newCase('Question', 'Web');

        Test.startTest();
        insert c;
        Test.stopTest();
        Assert.areEqual(0, mock.bodies.size(), 'trigger sends nothing without a matching route');

        MondayCaseService.syncCases(new List<Id>{ c.Id });
        Assert.areEqual('No Route', [SELECT Monday_Sync_Status__c FROM Case WHERE Id = :c.Id].Monday_Sync_Status__c);
    }

    @IsTest
    static void ownerChangeUpdatesItemAndQueueClearsIt() {
        Mock mock = new Mock();
        Test.setMock(HttpCalloutMock.class, mock);
        MondayCaseService.testRoutes = new List<Monday_Case_Route__mdt>();   // nothing new gets posted
        Case c = newCase('Information Change', 'Phone');
        insert c;
        update new Case(Id = c.Id, Monday_Item_Id__c = '555', Monday_Board_Id__c = '123');
        Group q = new Group(Name = 'Monday Test Queue', Type = 'Queue');
        System.runAs(new User(Id = UserInfo.getUserId())) {
            insert q;
            insert new QueueSobject(QueueId = q.Id, SobjectType = 'Case');
        }

        Test.startTest();
        update new Case(Id = c.Id, OwnerId = q.Id);   // trigger queues an update
        Test.stopTest();

        Assert.isTrue(mock.sent('change_multiple_column_values', '"personsAndTeams\\":[]'), 'queue owner clears the item owner');
        Assert.isFalse(mock.sent('users (emails', ''), 'no person to look up');
        Assert.areEqual(0, mock.count('create_item'), 'existing item is updated, not re-created');
        Assert.areEqual('Synced', [SELECT Monday_Sync_Status__c FROM Case WHERE Id = :c.Id].Monday_Sync_Status__c);
    }

    @IsTest
    static void mondayFailureIsRecordedOnCase() {
        Mock mock = new Mock();
        mock.fail = true;
        Test.setMock(HttpCalloutMock.class, mock);
        MondayCaseService.testRoutes = new List<Monday_Case_Route__mdt>{ route('MS', null, null) };

        Test.startTest();
        insert newCase('Information Change', 'Phone');
        Test.stopTest();

        Case c = [SELECT Monday_Sync_Status__c, Monday_Sync_Error__c, Monday_Item_Id__c FROM Case LIMIT 1];
        Assert.areEqual('Error', c.Monday_Sync_Status__c);
        Assert.isNull(c.Monday_Item_Id__c);
        Assert.isNotNull(c.Monday_Sync_Error__c);
    }

    // ─── Owner-board routes (route has no Board Id: post to the Case owner's own board) ───────

    private static Monday_Case_Route__mdt ownerBoardRoute(String caseType) {
        return new Monday_Case_Route__mdt(DeveloperName = 'Owner_' + caseType.replace(' ', '_'), Active__c = true,
            Case_Type__c = caseType, Initial_Status__c = 'New Case', Template_Item_Id__c = '42');
    }

    private static User otherUser() {
        User u = new User(LastName = 'Counselor', Alias = 'mcount', Email = 'counselor@example.com',
            Username = 'monday.counselor.' + System.currentTimeMillis() + '@example.com.sbx',
            ProfileId = UserInfo.getProfileId(), TimeZoneSidKey = 'America/Chicago',
            LocaleSidKey = 'en_US', EmailEncodingKey = 'UTF-8', LanguageLocaleKey = 'en_US');
        insert u;
        return u;
    }

    @IsTest
    static void ownerBoardRoutePostsToOwnersBoardInCaseTypeGroup() {
        Mock mock = new Mock();
        Test.setMock(HttpCalloutMock.class, mock);
        insert new Monday_Board__c(Name = 'Mine', Board_Id__c = '123');
        MondayCaseService.testRoutes = new List<Monday_Case_Route__mdt>{ ownerBoardRoute('QDRO') };

        Test.startTest();
        insert newCase('QDRO', 'Phone');
        Test.stopTest();

        Case c = [SELECT Monday_Item_Id__c, Monday_Board_Id__c, Monday_Sync_Status__c FROM Case LIMIT 1];
        Assert.areEqual('Synced', c.Monday_Sync_Status__c);
        Assert.areEqual('123', c.Monday_Board_Id__c, 'posted to the owner\'s board');
        Assert.isTrue(mock.sent('create_group', 'QDRO'), 'group named after the Case Type');
        Assert.isTrue(mock.sent('create_item', 'grp_new'));
        Assert.areEqual(0, mock.count('duplicate_item'), 'templates are ignored on owner-board routes');
    }

    @IsTest
    static void ownerWithoutBoardOrQueueOwnerWaits() {
        Mock mock = new Mock();
        Test.setMock(HttpCalloutMock.class, mock);
        MondayCaseService.testRoutes = new List<Monday_Case_Route__mdt>();   // inserts queue nothing
        Case mine = newCase('QDRO', 'Phone');
        insert mine;
        Group q = new Group(Name = 'Monday Test Queue', Type = 'Queue');
        System.runAs(new User(Id = UserInfo.getUserId())) {
            insert q;
            insert new QueueSobject(QueueId = q.Id, SobjectType = 'Case');
        }
        Case queued = newCase('QDRO', 'Phone');
        queued.OwnerId = q.Id;
        insert queued;
        MondayCaseService.testRoutes = new List<Monday_Case_Route__mdt>{ ownerBoardRoute('QDRO') };

        MondayCaseService.syncCases(new List<Id>{ mine.Id, queued.Id });

        Assert.areEqual(MondayCaseService.STATUS_NO_BOARD,
            [SELECT Monday_Sync_Status__c FROM Case WHERE Id = :mine.Id].Monday_Sync_Status__c);
        Assert.areEqual(MondayCaseService.STATUS_WAITING,
            [SELECT Monday_Sync_Status__c FROM Case WHERE Id = :queued.Id].Monday_Sync_Status__c);
        Assert.areEqual(0, mock.count('create_item'));
    }

    @IsTest
    static void reassignedCaseMovesToNewOwnersBoard() {
        Mock mock = new Mock();
        Test.setMock(HttpCalloutMock.class, mock);
        User other = otherUser();
        insert new Monday_Board__c(Name = 'Theirs', Board_Id__c = '456', OwnerId = other.Id);
        MondayCaseService.testRoutes = new List<Monday_Case_Route__mdt>();
        Case c = newCase('QDRO', 'Phone');
        insert c;
        MondayCaseService.testRoutes = new List<Monday_Case_Route__mdt>{ ownerBoardRoute('QDRO') };
        update new Case(Id = c.Id, Monday_Item_Id__c = '555', Monday_Board_Id__c = '123');

        Test.startTest();
        update new Case(Id = c.Id, OwnerId = other.Id);   // trigger queues the move
        Test.stopTest();

        c = [SELECT Monday_Item_Id__c, Monday_Board_Id__c, Monday_Sync_Status__c FROM Case WHERE Id = :c.Id];
        Assert.areEqual('Synced', c.Monday_Sync_Status__c);
        Assert.areEqual('456', c.Monday_Board_Id__c, 'now on the new owner\'s board');
        Assert.isTrue(mock.sent('create_item', '456'));
        Assert.isTrue(mock.sent('archive_item', '555'), 'old item archived');
    }

    @IsTest
    static void waitingCasePostsWhenAPersonTakesIt() {
        Mock mock = new Mock();
        Test.setMock(HttpCalloutMock.class, mock);
        User other = otherUser();
        insert new Monday_Board__c(Name = 'Theirs', Board_Id__c = '456', OwnerId = other.Id);
        MondayCaseService.testRoutes = new List<Monday_Case_Route__mdt>();
        Case c = newCase('QDRO', 'Phone');
        insert c;
        MondayCaseService.testRoutes = new List<Monday_Case_Route__mdt>{ ownerBoardRoute('QDRO') };
        // running user has no board: nothing posted yet
        MondayCaseService.syncCases(new List<Id>{ c.Id });

        Test.startTest();
        update new Case(Id = c.Id, OwnerId = other.Id);
        Test.stopTest();

        Assert.areEqual('456', [SELECT Monday_Board_Id__c FROM Case WHERE Id = :c.Id].Monday_Board_Id__c);
    }

    @IsTest
    static void fixedAssigneeGetsCaseWhoeverOwnsIt() {
        Mock mock = new Mock();
        Test.setMock(HttpCalloutMock.class, mock);
        User todd = otherUser();
        insert new Monday_Board__c(Name = 'Theirs', Board_Id__c = '456', OwnerId = todd.Id);
        Monday_Case_Route__mdt r = ownerBoardRoute('QDRO');
        // a sandbox username carries a suffix; the route names the base username
        r.Assign_To__c = todd.Username.substringBeforeLast('.');   // ...@example.com
        Monday_Case_Route__mdt missing = ownerBoardRoute('Estate');
        missing.Assign_To__c = 'nobody.here@example.com';
        MondayCaseService.testRoutes = new List<Monday_Case_Route__mdt>{ r, missing };

        Test.startTest();
        insert new List<Case>{ newCase('QDRO', 'Phone'), newCase('Estate', 'Phone') };   // owned by the running user
        Test.stopTest();

        Case qdro = [SELECT OwnerId, Monday_Board_Id__c, Monday_Sync_Status__c FROM Case WHERE Type = 'QDRO'];
        Assert.areEqual('456', qdro.Monday_Board_Id__c, 'on the assignee\'s board');
        Assert.areEqual(UserInfo.getUserId(), qdro.OwnerId, 'Salesforce owner unchanged');
        Assert.isTrue(mock.sent('users (emails', todd.Email), 'Monday person is the assignee');
        Case estate = [SELECT Monday_Sync_Status__c, Monday_Sync_Error__c FROM Case WHERE Type = 'Estate'];
        Assert.areEqual('Error', estate.Monday_Sync_Status__c);
        Assert.isTrue(estate.Monday_Sync_Error__c.contains('nobody.here@example.com'));
    }

    @IsTest
    static void groupNameFallsBackToTypeThenRecordType() {
        Monday_Case_Route__mdt r = new Monday_Case_Route__mdt(Group_Name__c = ' Team Group ');
        Assert.areEqual('Team Group', MondayCaseService.groupNameFor(new Case(Type = 'QDRO'), r));
        Assert.areEqual('QDRO', MondayCaseService.groupNameFor(new Case(Type = 'QDRO'), new Monday_Case_Route__mdt()));
        Assert.isNull(MondayCaseService.groupNameFor(new Case(), new Monday_Case_Route__mdt()));
    }

    @IsTest
    static void itemNameFallsBackToType() {
        Assert.areEqual('00001 - Callback Request',
            MondayCaseService.itemName(new Case(Type = 'Callback Request')).replace('null', '00001'));
    }
}
