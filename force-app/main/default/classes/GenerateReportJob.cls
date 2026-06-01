/**
 * GenerateReportJob
 * Queueable Apex — generates AI report via Claude API.
 * CRITICAL: All callouts must complete before any DML (Rule 1).
 * CRITICAL: public virtual class — enables test subclass override of makeHttpCall().
 * Author: Sagar Vyas | sf-sagarvyas
 */
public virtual class GenerateReportJob implements Queueable, Database.AllowsCallouts {

    private static final String ENDPOINT      = 'callout:AnthropicAPI/v1/messages';
    private static final String ANTHROPIC_VER = '2023-06-01';
    private static final String MODEL         = 'claude-sonnet-4-6';
    private static final Integer MAX_TOKENS      = 8000;
    private static final Integer MAX_SOQL_ROWS   = 200;
    private static final Integer TIMEOUT_MS      = 120000;
    private static final Integer MAX_SOQL_ATTEMPTS = 5;

    private Id      reportId;
    private String  requestText;
    private String  reportTitle;
    private String  userEmail;
    private String  userName;
    private String  dateRange;
    private String  ownerFilter;

    @TestVisible
    private List<AI_Schema_Knowledge__c> pendingKnowledge = new List<AI_Schema_Knowledge__c>();

    public GenerateReportJob(
        Id reportId, String requestText, String reportTitle,
        String userEmail, String userName,
        String dateRange, String ownerFilter
    ) {
        this.reportId    = reportId;
        this.requestText = requestText;
        this.reportTitle = reportTitle;
        this.userEmail   = userEmail;
        this.userName    = userName;
        this.dateRange   = dateRange;
        this.ownerFilter = ownerFilter;
    }

    public void execute(QueueableContext ctx) {
        String generatedSoql = '';
        String htmlReport    = '';
        Integer recordCount  = 0;

        try {
            // ALL CALLOUTS FIRST — zero DML before this block
            String schemaContext    = buildSchemaContext();
            String knowledgeContext = retrieveKnowledge(requestText);
            generatedSoql           = callClaudeForSOQL(requestText, schemaContext, knowledgeContext);
            SoqlResult soqlResult   = executeSoql(generatedSoql);
            recordCount             = soqlResult.records.size();
            generatedSoql           = soqlResult.soql;
            htmlReport              = callClaudeForHTML(requestText, reportTitle, soqlResult);
            sendReportEmail(htmlReport);

            // ALL DML AFTER ALL CALLOUTS
            updateStatus(reportId, 'Sent', generatedSoql, null, recordCount, null);
            recordSuccessPattern(requestText, generatedSoql);
            flushPendingKnowledge();

        } catch (ClaudeApiException e) {
            safeUpdateFailed(reportId, generatedSoql, 'AI service error: ' + e.getMessage());
            flushPendingKnowledge();
            sendErrorEmail('AI service error: ' + e.getMessage());
        } catch (SoqlExecutionException e) {
            safeUpdateFailed(reportId, generatedSoql, 'Data query error: ' + e.getMessage());
            flushPendingKnowledge();
            sendErrorEmail('Data query error: ' + e.getMessage());
        } catch (Exception e) {
            safeUpdateFailed(reportId, generatedSoql, e.getTypeName() + ': ' + e.getMessage());
            flushPendingKnowledge();
            sendErrorEmail(e.getTypeName() + ': ' + e.getMessage());
        }
    }

    @TestVisible
    protected virtual String makeHttpCall(String requestBody) {
        HttpRequest req = new HttpRequest();
        req.setEndpoint(ENDPOINT);
        req.setMethod('POST');
        req.setHeader('Content-Type', 'application/json');
        req.setHeader('anthropic-version', ANTHROPIC_VER);
        req.setTimeout(TIMEOUT_MS);
        req.setBody(requestBody);
        try {
            HttpResponse res = new Http().send(req);
            if (res.getStatusCode() != 200) {
                throw new ClaudeApiException(
                    'Claude API returned status ' + res.getStatusCode() +
                    ': ' + res.getBody().abbreviate(500)
                );
            }
            return res.getBody();
        } catch (ClaudeApiException e) {
            throw e;
        } catch (Exception e) {
            throw new ClaudeApiException('Network error: ' + e.getMessage());
        }
    }

    private String callClaude(String systemPrompt, String userMessage) {
        Map<String, Object> body = new Map<String, Object>{
            'model'      => MODEL,
            'max_tokens' => MAX_TOKENS,
            'system'     => systemPrompt,
            'messages'   => new List<Object>{
                new Map<String, Object>{ 'role' => 'user', 'content' => userMessage }
            }
        };
        String responseBody = makeHttpCall(JSON.serialize(body));
        Map<String, Object> parsed = (Map<String, Object>) JSON.deserializeUntyped(responseBody);
        List<Object> content = (List<Object>) parsed.get('content');
        if (content == null || content.isEmpty()) {
            throw new ClaudeApiException('Claude returned empty content array.');
        }
        Map<String, Object> block = (Map<String, Object>) content[0];
        String text = (String) block.get('text');
        if (String.isBlank(text)) {
            throw new ClaudeApiException('Claude returned blank text.');
        }
        return text;
    }

    private String callClaudeForSOQL(String question, String schemaContext, String knowledgeContext) {
        String systemPrompt =
            'Return ONLY raw SOQL. No explanation, no markdown, no code fences.\n' +
            'Always include WITH SECURITY_ENFORCED (before ORDER BY and LIMIT).\n' +
            'NEVER use DELETE, INSERT, UPDATE, UPSERT, MERGE.\n' +
            'Always include LIMIT clause (max 200).\n' +
            'Use ONLY fields listed in the schema.\n\n' +
            'FIELD NAME KNOWLEDGE BASE:\n' +
            'ServiceAppointment -> use AppointmentNumber (not Name)\n' +
            'WorkOrder -> use WorkOrderNumber (not Name)\n' +
            'Case -> use CaseNumber (not Name)\n' +
            'Order -> use OrderNumber (not Name)\n' +
            'Contract -> use ContractNumber (not Name)\n\n' +
            'MANDATORY DATE FILTER: Always add WHERE CreatedDate = ' + dateRange + ' AND ...\n' +
            'OWNER FILTER: ' + buildOwnerFilter() + '\n\n' +
            'SCHEMA:\n' + schemaContext +
            (String.isNotBlank(knowledgeContext) ? '\n\nKNOWLEDGE BASE:\n' + knowledgeContext : '');

        return cleanSoql(callClaude(systemPrompt, question));
    }

    private String buildOwnerFilter() {
        String userId = UserInfo.getUserId();
        if (ownerFilter == 'MINE') return 'OwnerId = \'' + userId + '\'';
        if (ownerFilter == 'MY_TEAM') return 'OwnerId = \'' + userId + '\' OR OwnerId IN (SELECT Id FROM User WHERE ManagerId = \'' + userId + '\')';
        if (ownerFilter == 'ALL') return 'No OwnerId filter';
        return 'OwnerId = \'' + ownerFilter + '\'';
    }

    private SoqlResult executeSoql(String rawSoql) {
        String soql = cleanSoql(rawSoql);
        String lastError = '';

        for (Integer attempt = 1; attempt <= MAX_SOQL_ATTEMPTS; attempt++) {
            try {
                List<SObject> records = Database.query(soql);
                if (records.size() > MAX_SOQL_ROWS) {
                    List<SObject> capped = new List<SObject>();
                    for (Integer i = 0; i < MAX_SOQL_ROWS; i++) capped.add(records[i]);
                    records = capped;
                }
                if (attempt > 1) recordHealedSOQL(soql, lastError, soql);
                return new SoqlResult(soql, records);
            } catch (QueryException e) {
                lastError = e.getMessage();
                if (attempt < MAX_SOQL_ATTEMPTS) {
                    recordFieldError(soql, lastError);
                    soql = cleanSoql(healSoql(soql, lastError, attempt));
                }
            }
        }
        throw new SoqlExecutionException('Query failed after ' + MAX_SOQL_ATTEMPTS + ' attempts: ' + lastError);
    }

    private String cleanSoql(String rawSoql) {
        String soql = rawSoql
            .replace('```soql', '').replace('```sql', '').replace('```', '').trim();

        if (!soql.containsIgnoreCase('WITH SECURITY_ENFORCED')) {
            Pattern p = Pattern.compile('(?i)\\b(ORDER BY|LIMIT|OFFSET)\\b');
            Matcher m = p.matcher(soql);
            if (m.find()) {
                soql = soql.substring(0, m.start()) + ' WITH SECURITY_ENFORCED ' + soql.substring(m.start());
            } else {
                soql = soql + ' WITH SECURITY_ENFORCED';
            }
        }
        if (!soql.containsIgnoreCase('LIMIT')) {
            soql = soql + ' LIMIT ' + MAX_SOQL_ROWS;
        }
        return soql;
    }

    private String healSoql(String brokenSoql, String error, Integer attempt) {
        String systemPrompt =
            'Fix ONLY what Salesforce is complaining about. Return ONLY raw SOQL.\n' +
            'ServiceAppointment has NO "Name" -> use AppointmentNumber.\n' +
            'WorkOrder has NO "Name" -> use WorkOrderNumber.\n' +
            'Case has NO "Name" -> use CaseNumber.\n' +
            'If relationship does not exist, remove it rather than guessing.';
        String userMsg = 'Fix this SOQL (attempt ' + attempt + '):\n' + brokenSoql + '\nError: ' + error;
        return callClaude(systemPrompt, userMsg);
    }

    private String callClaudeForHTML(String question, String title, SoqlResult result) {
        String dataJson = JSON.serialize(result.records).abbreviate(80000);

        // Call 4a: HTML shell with empty tbody
        String shellPrompt =
            'Output ONLY raw HTML starting with <!DOCTYPE html>.\n' +
            'Load Chart.js from https://cdnjs.cloudflare.com/ajax/libs/Chart.js/4.4.1/chart.umd.min.js\n' +
            'Structure: header -> executive summary -> metric cards -> charts -> EMPTY data table.\n' +
            'The <tbody> MUST have id="reportTableBody" and be completely empty.\n' +
            'Salesforce blue #0176D3 as primary colour. Negative in red #C62828. Positive in green #2E7D32.\n' +
            'NEVER display Id, OwnerId, CreatedById, SystemModstamp, IsDeleted, or 18-char SF record IDs.\n' +
            'Business user language only. Footer: "Generated by SF AI Insight Reporter. Internal use only."';

        String shellMsg = 'Title: ' + title + '\nQuestion: ' + question +
            '\nRecords: ' + result.records.size() + '\nData: ' + dataJson +
            '\nLeave <tbody id="reportTableBody"></tbody> completely empty.';

        String htmlShell = callClaude(shellPrompt, shellMsg);

        // Call 4b: <tr> rows only
        String rowsPrompt =
            'Generate ONLY <tr> elements. No DOCTYPE, no <html>, no <table>. One <tr> per record.\n' +
            'Format dates as "Month D, YYYY". Format currency with $ and commas. Boolean: Yes/No. Null: show - (dash).';
        String rowsMsg = 'Generate rows for: ' + dataJson;
        String rows = callClaude(rowsPrompt, rowsMsg);

        // Stitch
        String stitched = htmlShell.replace(
            '<tbody id="reportTableBody"></tbody>',
            '<tbody id="reportTableBody">' + rows + '</tbody>'
        );
        if (stitched == htmlShell) {
            Integer bodyClose = stitched.lastIndexOf('</body>');
            if (bodyClose >= 0) {
                stitched = stitched.substring(0, bodyClose) +
                    '<script>document.getElementById("reportTableBody").innerHTML=' +
                    JSON.serialize(rows) + ';</script></body>';
            }
        }
        return stitched;
    }

    private void sendReportEmail(String htmlContent) {
        Messaging.SingleEmailMessage email = new Messaging.SingleEmailMessage();
        email.setToAddresses(new List<String>{ userEmail });
        email.setSubject('Your report is ready: ' + reportTitle);
        email.setSaveAsActivity(false);

        List<OrgWideEmailAddress> owea = [
            SELECT Id FROM OrgWideEmailAddress LIMIT 1
        ];
        if (!owea.isEmpty()) email.setOrgWideEmailAddressId(owea[0].Id);

        email.setPlainTextBody('Hi ' + userName + ',\n\nYour report is attached. Open the .html file in any browser.\n\nSF AI Insight Reporter');

        String safeName = reportTitle.replaceAll('[^a-zA-Z0-9_\\- ]', '').trim().replace(' ', '_');
        if (String.isBlank(safeName)) safeName = 'report';

        Messaging.EmailFileAttachment att = new Messaging.EmailFileAttachment();
        att.setFileName(safeName.abbreviate(80) + '.html');
        att.setBody(Blob.valueOf(htmlContent));
        att.setContentType('text/html');
        email.setFileAttachments(new List<Messaging.EmailFileAttachment>{ att });

        Messaging.sendEmail(new List<Messaging.SingleEmailMessage>{ email });
    }

    private void sendErrorEmail(String errorMsg) {
        try {
            Messaging.SingleEmailMessage email = new Messaging.SingleEmailMessage();
            email.setToAddresses(new List<String>{ userEmail });
            email.setSubject('Report generation failed: ' + reportTitle);
            email.setPlainTextBody('Hi ' + userName + ',\n\nYour report could not be generated.\nError: ' + errorMsg + '\n\nSF AI Insight Reporter');
            email.setSaveAsActivity(false);
            Messaging.sendEmail(new List<Messaging.SingleEmailMessage>{ email });
        } catch (Exception e) {
            System.debug(LoggingLevel.WARN, 'sendErrorEmail failed: ' + e.getMessage());
        }
    }

    @TestVisible
    protected virtual String buildSchemaContext() {
        List<String> objects = new List<String>{
            'Opportunity','Account','Contact','Lead','Case',
            'Task','Event','ServiceAppointment','WorkOrder',
            'User','Campaign','Contract','Order','Quote'
        };
        List<String> lines = new List<String>();
        for (String objName : objects) {
            try {
                Schema.SObjectType sot = Schema.getGlobalDescribe().get(objName);
                if (sot == null) continue;
                Schema.DescribeSObjectResult objDesc = sot.getDescribe();
                lines.add('\n=== ' + objName + ' (Label: ' + objDesc.getLabel() + ') ===');
                if (objName == 'ServiceAppointment') lines.add('NOTE: NO "Name" field. Use AppointmentNumber.');
                else if (objName == 'WorkOrder')      lines.add('NOTE: NO "Name" field. Use WorkOrderNumber.');
                else if (objName == 'Case')           lines.add('NOTE: NO "Name" field. Use CaseNumber.');
                else if (objName == 'Order')          lines.add('NOTE: NO "Name" field. Use OrderNumber.');
                else if (objName == 'Contract')       lines.add('NOTE: NO "Name" field. Use ContractNumber.');
                Map<String, Schema.SObjectField> fields = objDesc.fields.getMap();
                Integer count = 0;
                for (String fieldName : fields.keySet()) {
                    Schema.DescribeFieldResult fd = fields.get(fieldName).getDescribe();
                    if (!fd.isAccessible()) continue;
                    if (fd.getType() == Schema.DisplayType.BASE64) continue;
                    if (fd.getType() == Schema.DisplayType.ENCRYPTEDSTRING) continue;
                    String fieldLine = '  ' + fieldName + ' (' + fd.getType().name() + ') "' + fd.getLabel() + '"';
                    if (fd.getType() == Schema.DisplayType.REFERENCE) {
                        List<Schema.SObjectType> refs = fd.getReferenceTo();
                        if (!refs.isEmpty()) fieldLine += ' -> ' + refs[0].getDescribe().getName();
                    }
                    lines.add(fieldLine);
                    if (++count >= 60) { lines.add('  ...more fields omitted'); break; }
                }
            } catch (Exception e) { /* object not in org */ }
        }
        return String.join(lines, '\n');
    }

    private String retrieveKnowledge(String question) {
        try {
            Set<String> mentionedObjects = new Set<String>();
            Map<String, String> keywords = new Map<String, String>{
                'appointment' => 'ServiceAppointment', 'work order' => 'WorkOrder',
                'opportunity' => 'Opportunity', 'account' => 'Account', 'contact' => 'Contact',
                'lead' => 'Lead', 'case' => 'Case', 'task' => 'Task', 'event' => 'Event',
                'campaign' => 'Campaign', 'contract' => 'Contract', 'quote' => 'Quote'
            };
            String qLower = question.toLowerCase();
            for (String kw : keywords.keySet()) {
                if (qLower.contains(kw)) mentionedObjects.add(keywords.get(kw));
            }
            for (String word : question.split('\\s+')) {
                String clean = word.replaceAll('[^a-zA-Z_]', '');
                if (clean.length() > 3 && clean.substring(0,1) == clean.substring(0,1).toUpperCase()) {
                    mentionedObjects.add(clean);
                }
            }
            List<AI_Schema_Knowledge__c> lessons = [
                SELECT Knowledge_Type__c, Object_API_Name__c, Lesson__c, Corrected_SOQL__c, Confidence_Score__c
                FROM AI_Schema_Knowledge__c
                WHERE Is_Active__c = true
                AND (Object_API_Name__c IN :mentionedObjects OR Object_API_Name__c = null OR Object_API_Name__c = '')
                WITH SECURITY_ENFORCED
                ORDER BY Confidence_Score__c DESC, Last_Used__c DESC NULLS LAST
                LIMIT 25
            ];
            if (lessons.isEmpty()) return '';
            List<String> parts = new List<String>();
            for (AI_Schema_Knowledge__c lesson : lessons) {
                String prefix = lesson.Knowledge_Type__c == 'FieldError'      ? 'KNOWN ERROR -- ' :
                                lesson.Knowledge_Type__c == 'HealedSOQL'      ? 'RESOLVED PATTERN -- ' :
                                lesson.Knowledge_Type__c == 'SuccessPattern'  ? 'PROVEN PATTERN -- ' :
                                lesson.Knowledge_Type__c == 'RelationshipFix' ? 'RELATIONSHIP RULE -- ' : 'KNOWLEDGE -- ';
                String part = prefix;
                if (String.isNotBlank(lesson.Object_API_Name__c)) part += '[' + lesson.Object_API_Name__c + '] ';
                part += lesson.Lesson__c;
                if (lesson.Knowledge_Type__c == 'HealedSOQL' && String.isNotBlank(lesson.Corrected_SOQL__c)) {
                    part += ' Corrected SOQL: ' + lesson.Corrected_SOQL__c;
                }
                parts.add(part);
            }
            return String.join(parts, '\n');
        } catch (Exception e) {
            System.debug(LoggingLevel.WARN, 'retrieveKnowledge failed: ' + e.getMessage());
            return '';
        }
    }

    private void recordFieldError(String soql, String error) {
        String objName = extractObjectName(soql);
        List<AI_Schema_Knowledge__c> existing = [
            SELECT Id, Use_Count__c FROM AI_Schema_Knowledge__c
            WHERE Knowledge_Type__c = 'FieldError' AND Object_API_Name__c = :objName
            AND CreatedDate >= LAST_N_DAYS:90 WITH SECURITY_ENFORCED LIMIT 1
        ];
        if (!existing.isEmpty()) {
            AI_Schema_Knowledge__c rec = existing[0];
            rec.Use_Count__c = (rec.Use_Count__c != null ? rec.Use_Count__c : 0) + 1;
            pendingKnowledge.add(rec);
        } else {
            pendingKnowledge.add(new AI_Schema_Knowledge__c(
                Object_API_Name__c = objName, Knowledge_Type__c = 'FieldError',
                Lesson__c = 'SOQL failed: ' + soql.abbreviate(500) + ' Error: ' + error.abbreviate(500),
                Failed_SOQL__c = soql, SF_Error_Message__c = error,
                Confidence_Score__c = 0.7, Use_Count__c = 1, Is_Active__c = true
            ));
        }
    }

    private void recordHealedSOQL(String failedSoql, String error, String correctedSoql) {
        pendingKnowledge.add(new AI_Schema_Knowledge__c(
            Object_API_Name__c = extractObjectName(correctedSoql), Knowledge_Type__c = 'HealedSOQL',
            Lesson__c = 'Query that caused "' + error.abbreviate(200) + '" was corrected.',
            Failed_SOQL__c = failedSoql, Corrected_SOQL__c = correctedSoql,
            Confidence_Score__c = 0.9, Use_Count__c = 0, Is_Active__c = true
        ));
    }

    private void recordSuccessPattern(String question, String soql) {
        Integer commaCount = soql.countMatches(',');
        Boolean hasWhereAndRelationship = soql.containsIgnoreCase('WHERE') && soql.contains('.');
        if (commaCount < 3 && !hasWhereAndRelationship) return;
        String objName = extractObjectName(soql);
        Integer recentCount = [
            SELECT COUNT() FROM AI_Schema_Knowledge__c
            WHERE Knowledge_Type__c = 'SuccessPattern' AND Object_API_Name__c = :objName
            AND CreatedDate >= LAST_N_DAYS:7
        ];
        if (recentCount >= 3) return;
        pendingKnowledge.add(new AI_Schema_Knowledge__c(
            Object_API_Name__c = objName, Knowledge_Type__c = 'SuccessPattern',
            Lesson__c = 'For a question like "' + question.abbreviate(200) + '", this SOQL worked: ' + soql.abbreviate(500),
            Corrected_SOQL__c = soql, Confidence_Score__c = 0.85, Use_Count__c = 0, Is_Active__c = true
        ));
    }

    private void flushPendingKnowledge() {
        if (pendingKnowledge.isEmpty()) return;
        try {
            List<AI_Schema_Knowledge__c> toInsert = new List<AI_Schema_Knowledge__c>();
            List<AI_Schema_Knowledge__c> toUpdate = new List<AI_Schema_Knowledge__c>();
            for (AI_Schema_Knowledge__c rec : pendingKnowledge) {
                if (rec.Id != null) { toUpdate.add(rec); } else { toInsert.add(rec); }
            }
            if (!toInsert.isEmpty()) Database.insert(toInsert, false);
            if (!toUpdate.isEmpty()) Database.update(toUpdate, false);
            pendingKnowledge.clear();
        } catch (Exception e) {
            System.debug(LoggingLevel.WARN, 'flushPendingKnowledge failed: ' + e.getMessage());
        }
    }

    private void safeUpdateFailed(Id rptId, String soql, String errorMsg) {
        try { updateStatus(rptId, 'Failed', soql, errorMsg, 0, null); } catch (Exception e) {}
    }

    private void updateStatus(Id rptId, String status, String soql, String errorMsg, Integer recCount, DateTime sentAt) {
        AI_Report__c rpt = new AI_Report__c(Id = rptId, Status__c = status);
        if (String.isNotBlank(soql))     rpt.Generated_SOQL__c = soql;
        if (String.isNotBlank(errorMsg)) rpt.Error_Detail__c   = errorMsg;
        if (recCount != null)            rpt.Record_Count__c   = recCount;
        if (sentAt   != null)            rpt.Sent_At__c        = sentAt;
        if (status == 'Sent')            rpt.Sent_At__c        = System.now();
        update rpt;
    }

    private String extractObjectName(String soql) {
        Pattern p = Pattern.compile('(?i)FROM\\s+(\\w+)');
        Matcher m = p.matcher(soql);
        return m.find() ? m.group(1) : 'Unknown';
    }

    // Inner classes
    public class SoqlResult {
        public String soql;
        public List<SObject> records;
        public SoqlResult(String soql, List<SObject> records) { this.soql = soql; this.records = records; }
    }

    public class ClaudeApiException extends Exception {}
    public class SoqlExecutionException extends Exception {}
    public class EmailDeliveryException extends Exception {}
}
