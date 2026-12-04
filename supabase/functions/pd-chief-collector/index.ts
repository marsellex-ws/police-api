import { collectChiefManual } from '../../../chief-manual.js';
import { collectChiefNews } from '../../../chief-log.js';
import { collectChiefOnline } from '../../../chief-online.js';
import { collectStaffOnline } from '../../../staff-online.js';

const base = Deno.env.get('SUPABASE_URL')?.replace(/\/$/, '');
const secrets = JSON.parse(Deno.env.get('SUPABASE_SECRET_KEYS') || '{}');
const key = secrets.default || Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');

class HttpError extends Error {
  constructor(readonly status: number, message: string) { super(message); }
}

async function supabase(method: string, path: string, body?: unknown, opts?: {errors?:Record<string,string>}) {
  if (!base || !key) throw new HttpError(503, 'База недоступна');
  const headers = new Headers({apikey:key, Accept:'application/json'});
  if (key.startsWith('eyJ')) headers.set('Authorization', 'Bearer ' + key);
  if (body !== undefined) headers.set('Content-Type','application/json');
  const response = await fetch(base + '/rest/v1/' + path,{
    method,headers,signal:AbortSignal.timeout(12000),
    body:body === undefined ? undefined : JSON.stringify(body)
  });
  const result = await response.text();
  if (!response.ok) {
    const problem = JSON.parse(result || '{}');
    const message = opts?.errors?.[problem.code];
    if (message) throw new HttpError(response.status,message);
    throw new HttpError(502,'База не подтвердила запрос');
  }
  return result ? JSON.parse(result) : null;
}

async function readJson(request: Request, limit: number) {
  const size = Number(request.headers.get('Content-Length'));
  if (size>limit) throw new HttpError(413,'Запрос слишком большой');
  const reader = request.body?.getReader();
  if (!reader) throw new HttpError(400,'Пустой запрос');

  const buffer = new Uint8Array(limit);
  let length = 0;
  try {
    for (;;) {
      const {done,value} = await reader.read();
      if (done) break;
      if (length + value.length>limit) {
        await reader.cancel();
        throw new HttpError(413,'Запрос слишком большой');
      }
      buffer.set(value,length);
      length += value.length;
    }
  } finally { reader.releaseLock(); }
  try {
    return JSON.parse(new TextDecoder().decode(buffer.subarray(0,length)));
  } catch {
    throw new HttpError(400,'Некорректный JSON');
  }
}

const handlers = new Map([
  ['POST collector',collectChiefNews],
  ['GET online-collector',collectChiefOnline],
  ['POST online-collector',collectChiefOnline],
  ['POST staff-online',collectStaffOnline],
  ['POST manual-credit',collectChiefManual]
]);

Deno.serve(async request => {
  const route = new URL(request.url).pathname.split('/').pop();
  const handler = handlers.get(request.method + ' ' + route);
  const headers = new Headers({'Cache-Control':'no-store, private'});
  let result: Response | undefined;
  let status = 200;
  const res = {
    setHeader(name:string,value:string) { headers.set(name,value); },
    writeHead(code:number, extra:Record<string,string>) {
      status = code;
      for (const [name,value] of Object.entries(extra)) headers.set(name,value);
    },
    end(body:string) { result = new Response(body,{status,headers}); }
  };
  const send = (_response:unknown,status:number,data:unknown) => {
    res.writeHead(status,{'Content-Type':'application/json; charset=utf-8'});
    res.end(JSON.stringify(data));
  };

  try {
    if (!handler) throw new HttpError(404,'Маршрут сборщика не найден');
    const authorization = request.headers.get('Authorization') || '';
    if (!/^Bearer [0-9a-f]{64}$/.test(authorization)) throw new HttpError(401,'Введите ключ сборщика');
    await handler({
      req:{method:request.method,headers:{authorization}},res,supabase,
      rpc:(name:string,args:unknown,opts?:{errors?:Record<string,string>})=>supabase('POST','rpc/'+name,args,opts),
      bodyJson:(_req:unknown,limit:number)=>readJson(request,limit),
      send,HttpError
    });
  } catch (error) {
    const http = error instanceof HttpError;
    send(res,http ? error.status : 502,{ok:false,error:http ? error.message : 'Сборщик не получил ответ базы'});
  }
  return result ?? new Response(null,{status:502,headers});
});
