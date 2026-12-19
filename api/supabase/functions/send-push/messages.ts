// The words of each push notification. The inbox text in the apps comes from the i18n strings; push text is
// built here, in English, from the same kind + params that private.notify() stored.

export type PushMessage = { title: string; body: string };
type Params = Record<string, unknown>;

const text = (v: unknown, fallback = ''): string => (typeof v === 'string' && v.trim() ? v.trim() : fallback);

export function messageFor(kind: string, params: Params): PushMessage {
  switch (kind) {
    case 'job_offer':
      return {
        title: 'New booking offer',
        body: `A ${text(params.trade, 'service')} job near you is waiting. Open Fixzeo Pro to accept.`,
      };
    case 'material_order':
      return {
        title: 'New material request',
        body: `${text(params.shop_name, 'Your shop')} has a request waiting. Confirm or decline it.`,
      };
    case 'material_update': {
      const shop = text(params.shop_name, 'The shop');
      switch (params.result) {
        case 'confirmed':
          return { title: 'Materials confirmed', body: `${shop} set aside your materials.` };
        case 'ready':
          return { title: 'Materials ready', body: `${shop} has your materials ready to collect.` };
        case 'declined':
          return { title: 'Shop declined', body: `${shop} could not supply the items. Choose another shop.` };
        case 'timeout':
          return { title: 'Shop did not answer', body: `${shop} did not answer in time. Choose another shop.` };
        case 'cancelled':
          return { title: 'Request cancelled', body: `The expert cancelled a request to ${shop}.` };
        default:
          return { title: 'Material update', body: `There is an update from ${shop}.` };
      }
    }
    case 'repair_update': {
      switch (params.status) {
        case 'approved':
          return { title: 'Repair approved', body: 'The customer approved a repair at your workshop.' };
        case 'declined':
          return { title: 'Repair declined', body: 'The customer declined the workshop proposal.' };
        case 'picked_up':
          return { title: 'Appliance on its way', body: 'An appliance was picked up for your workshop.' };
        case 'at_shop':
          return { title: 'Appliance received', body: 'An appliance reached your workshop.' };
        case 'ready':
          return { title: 'Repair ready', body: 'A repair at your workshop is ready for delivery.' };
        case 'delivered':
          return { title: 'Repair delivered', body: 'A repaired appliance was handed back to the customer.' };
        default:
          return { title: 'Repair update', body: 'A repair at your workshop has moved on.' };
      }
    }
    case 'business_status': {
      const name = text(params.name, 'Your business');
      switch (params.status) {
        case 'active':
          return { title: 'Business approved', body: `${name} is approved and live.` };
        case 'rejected':
          return { title: 'Business not accepted', body: `${name} was not accepted. Open the app to see why.` };
        case 'paused':
          return { title: 'Business paused', body: `${name} was paused. Open the app for details.` };
        default:
          return { title: 'Business update', body: `There is an update on ${name}.` };
      }
    }
    default:
      return { title: 'Fixzeo', body: 'You have a new notification.' };
  }
}
