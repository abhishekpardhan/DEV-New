# Agentforce in Dev1: What We Have Built

*Read-only review of the Dev1 sandbox (`safeforce1--dev`) and this repo, 19 Nov 2026. Nothing in the org was changed.*

---

## 1. Quick summary

- There are **4 bots/agents** in Dev1. **2 of them are Agentforce agents**: **Sahay** and **Search Agent**. The other 2 are old Einstein Bots, which work on menus and keywords and do not use AI reasoning.
- **Sahay** is the main piece of work. It is a customer-facing chat agent for Safexpress customers. **Version 33 is live.**
- Sahay can do **6 things for customers**: track a waybill, raise an urgent delivery request, take a post-delivery complaint, register a business enquiry, register a booking/pickup request, and answer general FAQs.
- Sahay uses **6 custom Apex actions**, **1 standard action** (knowledge search) and **8 custom LWCs**, which show the forms and cards inside the chat.
- Customers reach Sahay through the **"Demo Agent Chat Sahay"** web chat (Embedded Messaging).
- **Search Agent** is an internal agent for employees. It was created on 4 Nov 2026 and is still a basic out-of-the-box setup with one action (knowledge search).

---

## 2. All agents in Dev1

| Agent | What kind | Who uses it | Status in org | Created by |
|---|---|---|---|---|
| **Sahay** | Agentforce **Service** Agent (Agent Script) | External customers in chat | **Active: v33** (v1 to v32 inactive) | Rohit Deshmukh, Oct 2026. v33 was last changed by Geetansh Sharma |
| **Search Agent** | Agentforce **Employee** Agent | Internal staff | **Active: v1** | Vishal Bawane, 4 Nov 2026 |
| Safexpress Enhanced AutoBot | Old Einstein Bot (menus) | WhatsApp channel +91 97170 33113 | v4 active, but that WhatsApp channel is **inactive** | Rahul Chitkara, 2025 |
| Safexpress AutoBot | Old Einstein Bot (menus) | none | All versions inactive | 2021 |

> "Safexpress_Service_Agent" also appears in the repo (`aiAuthoringBundles/`). It is a **draft built from a Salesforce template**, with sample topics like Reservations and Orders. It was **never published** as an agent in Dev1, so you can ignore it.

---

## 3. Sahay: how it works (in simple words)

1. The customer opens the chat. Sahay says: *"Namaste! Welcome to Safexpress…"*
2. The **Agent Router** reads the message and decides which **topic** should handle it. In Agent Script, topics are called *subagents*.
3. The topic follows its own instructions. When it needs data or needs to create a record, it calls an **action** (Apex).
4. The topic shows a **form** or a **card** in the chat. These are LWCs.
5. A Case is created. Sahay gives the customer the **case number** as their reference.

**General rules Sahay follows everywhere:**
- It replies in **Hindi/Hinglish** if the customer writes that way. Otherwise it replies in English. Forms and cards always show in English.
- It never asks the customer to call or email. It never shares prices or internal system names.
- It **never collects personal details in chat**. Details are always collected through the secure forms.
- It raises an urgent delivery only when the customer clearly asks for it.

**AI models used:** the Router uses Claude Opus 5.5 (`DefaultBedrockAnthropicClaude55Opus`). The Booking topic uses GPT-5.6 (`DefaultGPT56Terra`). The other topics use the agent's default model.

---

## 4. Sahay topics, their conditions and actions

| # | Topic (subagent) | When it is used (condition) | Actions used | What the customer sees |
|---|---|---|---|---|
| 0 | **Agent Router** (start) | Every message. It only routes and never answers by itself. **Special rule:** if the booking form was shown and the booking is not finished yet (`bk_form_shown = YES` and `bk_case_status ≠ SUCCESS`), the next reply goes to Booking. | Moves the chat to one of the topics below | none |
| 1 | **Waybill Enquiry** | The customer asks about shipment or consignment status. | **Waybill status check** (`SafexpressWaybillEnquiryAction`), **Submit Urgent Delivery Form** (`SafexpressUrgentDeliveryAction`) | A shipment status card, and an urgent delivery form |
| 2 | **Post Delivery Escalation** | Complaint after delivery: damage, short delivery, delay, wrong item, staff behaviour. | **Submit Damage Escalation Form** (`SafexpressDamageEscalationAction`) | A complaint form with document/photo upload |
| 3 | **Business Enquiry** | The customer wants to do business with Safexpress: B2B, bulk shipments, a business account, partnership, or talking to sales. | **Create Business Enquiry** (`SafexpressBusinessEnquiryService`) | A business enquiry form |
| 4 | **Booking Pickup Request** | Book a shipment or request a pickup ("pickup chahiye"). Also every message while the booking form is open. | **Submit Booking Form** (`BookingRequestFormAction`), **Create Booking Request Case** (`BookingRequestCaseAction`), **Start new booking** (clears the saved values) | A booking form |
| 5 | **General FAQ** | General questions about the company, its policies or procedures. | **Answer Questions with Knowledge** (standard action) | Text answer |
| 6 | **Off Topic** | The question has nothing to do with Safexpress. | none | A polite message bringing the chat back to supported topics |
| 7 | **Ambiguous Question** | The request is too unclear. | none | Sahay asks the customer for more detail |

### Key conditions inside each topic

**Waybill Enquiry**
- The waybill number must be **exactly 12 digits**, and all digits cannot be the same.
- A new waybill number in the same chat starts the check again from the beginning.
- An urgent delivery request is allowed **only if** the customer asked for it **and** the status is **"In Transit"** or **"Arrived at Destination"**. For other statuses (Delivered, Out for Delivery and so on), Sahay politely refuses.
- Urgent request results: `CREATED` means a new case was created. `EXISTING` means a case is already open, and Sahay shares that case number.

**Post Delivery Escalation**
- **New complaint:** Sahay shows the form. The form collects the waybill number, mobile, email and documents.
- Form results:
  - `CREATED`: a new case was created.
  - `PROOF_ADDED`: the documents were added to an open case that already existed.
  - `EXISTING_WITH_PROOF`: a case is already open and it already has documents.
  - `NOT_SUBMITTED`: the customer did not complete the form.
- **Existing case status** (an 8-digit case number starting with 0): the instructions say Sahay should verify the customer first. ⚠️ See the gaps in section 10.

**Business Enquiry**
- The customer fills the form and clicks **"Submit Request"** inside the form. That registers the enquiry. The chat Submit button only confirms it.
- Form results:
  - `CREATED`: a new enquiry was registered.
  - `DUPLICATE`: an enquiry with the same mobile number and email already exists.
  - `FORM_INCOMPLETE`: the customer clicked the chat Submit before finishing the form.
  - `ERROR`: the request could not be processed.
- Updates to an enquiry that is already registered are **not allowed**. A *new* enquiry is always allowed.
- If the customer refuses the form or types their details in chat, Sahay does not save anything and offers the form again.

**Booking Pickup Request** (the most rule-based topic)
- Sahay shows the form, and the customer submits it. The **Submit Booking Form** action checks the details (`VALID`, `INVALID` or `ERROR`).
- If the result is `VALID`, Sahay **automatically** runs **Create Booking Request Case**. The result is `SUCCESS`, `INVALID_DATA`, `NOT_SERVICEABLE` or `ERROR`.
- If the result is `INVALID`, Sahay shows the form again, pre-filled with the details that were correct.
- After `SUCCESS`, the booking is locked. A new booking is allowed only through "start new booking".
- Pincodes are checked against the `Pincode__c` object.

---

## 5. Actions (what runs in the background)

| Action name in the agent | Type | Apex class / target | What it does |
|---|---|---|---|
| Safexpress Waybill Status (with case & de-duplication) | Apex | `SafexpressWaybillEnquiryAction` | Calls the waybill tracking API through `GetWayBillStatusAPI` and returns a status card |
| Submit Urgent Delivery Form | Apex | `SafexpressUrgentDeliveryAction` | Reads the urgent form and creates or finds an urgent case |
| Submit Damage Escalation Form | Apex | `SafexpressDamageEscalationAction` → `SafexpressPostDeliveryStatusAction` | Creates the complaint case or adds documents to an existing case |
| Create Business Enquiry | Apex | `SafexpressBusinessEnquiryService` | Confirms the enquiry case. It replaced the old "Create Business Enquiry Case" flow |
| Submit Booking Form | Apex | `BookingRequestFormAction` | Checks the booking details again on the server. It does not save anything |
| Create Booking Request Case | Apex | `BookingRequestCaseAction` | Finds or creates the Contact by mobile number, creates the Booking Request case and links it to the chat session |
| Answer Questions with Knowledge | Standard | `streamKnowledgeSearch` | Searches Knowledge articles |

**Other classes used by the LWCs** (they are not agent actions): `AgentforceImageUploadController` (file upload), `SafexpressUrgentDeliveryController`, `PincodeLookupService` and `SafexpressBookingRequestService`.

**Action library in the repo** (`genAiFunctions/`): it has 13 action definitions. Some are older versions, for example several Waybill variants, `Check_Pincode_Serviceability` V1/V2 and a flow-based Post Delivery action. Only the actions in the table above are used by the live v33.

---

## 6. LWCs used in the chat

Each LWC is connected to the agent through a **Lightning Type** (folder `lightningTypes/`).

| LWC | Kind | Lightning Type | Used by |
|---|---|---|---|
| `safexpressWaybillEnquiryLWCCard` | Output card | `Waybill_Enquiry_UI_Card` | Waybill status result |
| `safexpressUrgentDeliveryForm` | Input form | `safexpressUrgentDeliveryForm` | Urgent delivery |
| `agentforceImageUpload` | Input form with upload | `safexpressDamageEscalationForm` | Post-delivery complaint |
| `sfxBusinessEnquiryForm` | Input form | `SafexpressBusinessEnquiryForm` | Business enquiry |
| `bookingRequestForm` | Input form | `bookingRequestForm` | Booking/pickup |
| `pincodeLocationCard` | Output card | `Safexpress_Pincode_Location` | Pincode location (older version) |
| `agentforceChatShipmentCard` | Output card | `safexpressWaybillType`, `safexpressShipmentCardType` | Older shipment card |
| `deliveryEscalationCaseLwc` | Output card | none | Not connected to any Lightning Type |

*Input form* means the customer fills it in the chat. *Output card* means it only displays a result.

---

## 7. Where to see it and how to use it

**Seeing it in Setup (Dev1)**
- **Setup → Agentforce Agents → Sahay** opens the agent. Open it in **Agentforce Builder** to see the topics, instructions and actions. **Version 33 is active.**
- **Setup → Agentforce Agents → Search Agent** opens the employee agent.
- **Setup → Messaging Settings → "Demo Agent Chat Sahay"** is the chat channel.
- **Setup → Embedded Service Deployments → "Demo_Agent_Chat_Sahay"** is the web chat widget.
- **Setup → Flows → "Demo Agent Sahay Route Flow"** sends chats to Sahay.

**Testing it**
- **Agentforce Builder → Preview** (the conversation preview panel) lets you chat with Sahay directly.
- Or use the CLI from this repo: `sf agent preview -o Dev1`
- There is a test suite with **20 test cases**: `aiEvaluationDefinitions/testingq_1xK8u2`. ⚠️ It targets **v23**, not the live v33.

**How a real customer reaches Sahay**
1. The customer opens the website chat widget (Embedded Messaging, Web).
2. Messaging Channel **Demo Agent Chat Sahay** runs the **Demo Agent Sahay Route Flow**.
3. That flow routes the chat to **Sahay**. The fallback queue is **Agent Sahay Fallback Queue**.

**Search Agent** is for logged-in employees. It shows up for users who have its access permission set (see section 8).

**In the repo**
- Live Sahay script: `force-app/main/default/aiAuthoringBundles/Sahay_33/Sahay_33.agent`. It is **identical** to what is active in the org (I checked).
- `Sahay_1` … `Sahay_32` are older versions. `Sahay` (no number) is a draft working copy.

---

## 8. Users and permissions

### Agent running user (Sahay acts as this user)
| User | Profile | Permission sets |
|---|---|---|
| **Safexpress Service Agent Dev** (`sfdc.admin.dev@safexpress.com`) | Einstein Agent User | Agentforce Chat Agent Permission Set · Agentforce Agent Sahay Permissions · AgentforceServiceAgentUserPsg |

### Custom permission sets for Sahay
| Permission set | Gives access to Apex | Assigned to |
|---|---|---|
| **Agentforce Chat Agent Permission Set** | Waybill, Urgent Delivery (action + controller), Damage Escalation, Post Delivery, Business Enquiry, Image Upload, Booking Request Service | Agent user, Rohit Deshmukh, Geetansh Sharma |
| **Agentforce Agent Sahay Permissions** (`NextGen_…`) | Waybill, Booking Form, Booking Case, Pincode Lookup | Agent user, **Agent Sahay Site Guest User**, Rohit Deshmukh |

### Who can use Search Agent
| Permission set | Assigned to |
|---|---|
| **Search Agent Access** (`SentOS_Agent_Access`) | Gives access to Search Agent |
| **Agentforce Coworker User** (group `Access_Ai_Search`) | Rohit Deshmukh, Vaibhav Markale, Vishal Bawane, Rudra Pratap Singh |

**Customers do not need a Salesforce licence.** They chat as anonymous web visitors. Inside the chat, the forms run as the **site guest user**, while the agent actions run as the **agent user**.

---

## 9. Other Agentforce items

- **Agent scorers** (quality monitoring for Sahay): Abandonment, Deflection and Quality are **active**. Billing Outcome and Session Notes are inactive.
- **Messaging channels in Dev1:**
  - Demo Agent Chat Sahay (Web, active)
  - WhatsApp +91 73032 48926 (active)
  - WhatsApp +91 97170 33113 (inactive, routes to the old AutoBot)
  - Voice (active)
- **Related flows:**
  - `Agentfo` (Agentforce chat case creation/update, active)
  - `Post_Delivery_Escalation_Chat_Agent_flow` (active, older approach)
  - `Create_Business_Enquiry_Case` (active, replaced by Apex)
  - `AgentforceAgentWhatsappCommunication` (**no active version**)

---

## 10. Gaps worth knowing (found during review, nothing changed)

1. **Checking an existing complaint case does not work yet.** The Post Delivery topic's instructions say "verify the customer, then Get Case By Verified Case Number". But **v33 has no verification action and no case lookup action** in that topic. Sahay cannot actually do this step.
2. **General FAQ has no knowledge source.** `rag_feature_config_id` is empty, so FAQ answers may come back empty unless default Knowledge search works.
3. **Possible guest-user access gap.** The chat forms call these Apex classes as the site guest user: `AgentforceImageUploadController`, `SafexpressPostDeliveryStatusAction`, `SafexpressUrgentDeliveryController`, `SafexpressBusinessEnquiryService` and `SafexpressBookingRequestService`. Neither the guest permission set nor any profile I found gives the guest user access to these classes. Test the forms in the real web chat (not only Builder Preview) to confirm.
4. **`SafexpressBookingRequestService` exists in the org but not in the repo.** The `bookingRequestForm` LWC uses it, so retrieve it to keep the repo complete.
5. **The test suite is out of date.** It targets v23, while v33 is live.
6. **There are many leftover versions.** Sahay has 21 planner versions in the org and 34 bundles in the repo. Consider cleaning these up later, with approval.
7. **The repo's `bots/Sahay` folder only has `v9`.** The live `v33` bot version has not been retrieved into source.
