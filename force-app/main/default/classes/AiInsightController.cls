/**
 * AiInsightController
 * Public with sharing @AuraEnabled controller for the LWC.
 * Author: Sagar Vyas | sf-sagarvyas
 */
public with sharing class AiInsightController {

    @AuraEnabled
    public static Id submitRequest(
        String requestText,
        String reportTitle,
        String dateRange,
        String ownerFilter
    ) {
        if (String.isBlank(requestText)) {
            throw new AuraHandledException('Please describe what you would like to know.');
        }

        User currentUser = [SELECT Id, Email, Name FROM User WHERE Id = :UserInfo.getUserId() LIMIT 1];
        if (String.isBlank(currentUser.Email)) {
            throw new AuraHandledException(
                'Your Salesforce user record does not have an email address. ' +
                'Please ask your administrator to update it.'
            );
        }

        String safeTitle      = String.isBlank(reportTitle)  ? requestText.abbreviate(100) : reportTitle.trim();
        String safeDateRange  = String.isBlank(dateRange)    ? 'THIS_FISCAL_YEAR'          : dateRange.trim();
        String safeOwnerFilter = String.isBlank(ownerFilter) ? 'MINE'                       : ownerFilter.trim();

        AI_Report__c report = new AI_Report__c(
            Request_Text__c      = requestText,
            Report_Title__c      = safeTitle,
            Status__c            = 'Queued',
            Date_Range_Filter__c = safeDateRange,
            Owner_Filter__c      = safeOwnerFilter
        );
        insert report;

        System.enqueueJob(new GenerateReportJob(
            report.Id, requestText, safeTitle,
            currentUser.Email, currentUser.Name,
            safeDateRange, safeOwnerFilter
        ));

        return report.Id;
    }

    @AuraEnabled(cacheable=true)
    public static List<User> getSubordinates() {
        return [
            SELECT Id, Name FROM User
            WHERE ManagerId = :UserInfo.getUserId() AND IsActive = true
            WITH SECURITY_ENFORCED ORDER BY Name ASC LIMIT 50
        ];
    }

    @AuraEnabled(cacheable=true)
    public static List<AI_Report__c> getMyReports() {
        return [
            SELECT Id, Name, Report_Title__c, Request_Text__c, Status__c,
                   Sent_At__c, Record_Count__c, Error_Detail__c,
                   CreatedDate, Date_Range_Filter__c, Owner_Filter__c
            FROM AI_Report__c
            WHERE OwnerId = :UserInfo.getUserId()
            ORDER BY CreatedDate DESC LIMIT 20
        ];
    }

    @AuraEnabled
    public static String getReportSOQL(Id reportId) {
        List<AI_Report__c> reports = [
            SELECT Generated_SOQL__c FROM AI_Report__c
            WHERE Id = :reportId AND OwnerId = :UserInfo.getUserId() LIMIT 1
        ];
        if (reports.isEmpty()) throw new AuraHandledException('Report not found or access denied.');
        return reports[0].Generated_SOQL__c;
    }
}
