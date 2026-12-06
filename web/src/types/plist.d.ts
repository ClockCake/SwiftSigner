declare module 'plist' {
  export type PlistValue =
    | string
    | number
    | boolean
    | Date
    | Buffer
    | PlistObject
    | PlistArray;

  export interface PlistObject {
    [key: string]: PlistValue;
  }

  export type PlistArray = PlistValue[];

  export function parse(xml: string): PlistValue;
  export function build(obj: PlistValue): string;
}
